import Foundation
import NaturalLanguage

/// A window of a track's timeline that the gate judges as one unit.
struct QualitySpan: Codable, Equatable {
    let start: TimeInterval
    let end: TimeInterval

    var duration: TimeInterval {
        end - start
    }

    func contains(_ segment: TimestampedSegment) -> Bool {
        let mid = (segment.start + segment.end) / 2
        return mid >= start && mid < end
    }

    func intersects(_ segment: TimestampedSegment) -> Bool {
        segment.end > start && segment.start < end
    }
}

/// What the gate found wrong with one span of one engine's output.
struct SpanFlags: Codable, Equatable {
    /// The VAD heard speech, the engine wrote (almost) nothing.
    var speechWithoutWords = false
    /// The span's text is in a language the rest of the meeting is not.
    var wrongLanguage = false
    /// A phrase repeated in a loop.
    var repetitionLoop = false
    /// Mean token confidence below the threshold.
    var lowConfidence = false
    /// Most of the span's duration sits in low-confidence segments.
    var lowConfidenceShare = false

    var hardCount: Int {
        [speechWithoutWords, wrongLanguage, repetitionLoop].count(where: \.self)
    }

    var softCount: Int {
        [lowConfidence, lowConfidenceShare].count(where: \.self)
    }

    /// One hard flag, or two soft ones.
    var fails: Bool {
        hardCount > 0 || softCount >= 2
    }

    /// Hard flags count double; used only to compare two failing versions.
    var severity: Int {
        hardCount * 2 + softCount
    }
}

/// The gate's verdict on one span of one engine's output.
struct SpanAssessment: Codable, Equatable {
    let span: QualitySpan
    /// Seconds of VAD speech inside the span; nil when VAD did not run.
    let speechSeconds: TimeInterval?
    let words: Int
    /// Dominant language of the span text (ISO 639-1), nil when too short or unsure.
    let language: String?
    let meanConfidence: Float?
    let flags: SpanFlags

    /// Words per second of speech; nil without VAD or without speech.
    var wordsPerSpeechSecond: Double? {
        guard let speechSeconds, speechSeconds > 0 else { return nil }
        return Double(words) / speechSeconds
    }
}

/// Deterministic quality checks over a transcript, span by span, and the rules
/// that pick between two engines' versions of a span. Pure: no engine, no audio,
/// no model; the caller supplies segments and VAD speech regions.
///
/// See docs/plans/2026-12-01-dual-engine-fallback.md.
enum SpanQualityGate {
    struct Thresholds: Equatable {
        var windowSeconds: TimeInterval = 30
        /// How far a window edge may move to land in a pause between speech regions.
        var cutTolerance: TimeInterval = 5
        var minSpeechSeconds: TimeInterval = 5
        var minWordsPerSpeechSecond = 0.8
        var languageMinWords = 8
        var languageMinProbability = 0.8
        var repetitionMinRepeats = 4
        var repetitionMaxN = 6
        /// Single-word repeats are common in speech ("no no no"), so they need more.
        var singleWordMinRepeats = 8
        var lowMeanConfidence: Float = 0.55
        var lowSegmentConfidence: Float = 0.4
        var lowConfidenceDurationShare = 0.5
    }

    // MARK: - Windows

    /// Split `[0, duration)` into windows of about `windowSeconds`, moving each
    /// cut to the middle of the nearest pause between speech regions when one is
    /// within `cutTolerance`, so a cut does not land mid-utterance.
    static func windows(
        duration: TimeInterval, speech: [SpeechRegion]?, thresholds: Thresholds = Thresholds(),
    ) -> [QualitySpan] {
        guard duration > 0 else { return [] }
        let regions = (speech ?? []).sorted { $0.start < $1.start }
        let pauses: [TimeInterval] = zip(regions, regions.dropFirst()).compactMap { previous, next in
            next.start > previous.end ? (previous.end + next.start) / 2 : nil
        }
        var spans: [QualitySpan] = []
        var start: TimeInterval = 0
        while duration - start > thresholds.windowSeconds * 1.5 {
            let target = start + thresholds.windowSeconds
            let nearest = pauses
                .filter { abs($0 - target) <= thresholds.cutTolerance && $0 > start }
                .min { abs($0 - target) < abs($1 - target) }
            let cut = nearest ?? target
            spans.append(QualitySpan(start: start, end: cut))
            start = cut
        }
        spans.append(QualitySpan(start: start, end: duration))
        return spans
    }

    // MARK: - Assessment

    /// The meeting's languages: the (up to) two most frequent span languages,
    /// weighted by word count. A span outside this set is flagged.
    static func meetingLanguages(_ segments: [TimestampedSegment], windows: [QualitySpan],
                                 thresholds: Thresholds = Thresholds()) -> Set<String> {
        Set(rankedMeetingLanguages(segments, windows: windows, thresholds: thresholds).prefix(2))
    }

    /// Span languages, most words first.
    static func rankedMeetingLanguages(_ segments: [TimestampedSegment], windows: [QualitySpan],
                                       thresholds: Thresholds = Thresholds()) -> [String] {
        var weight: [String: Int] = [:]
        for window in windows {
            let text = joinedText(segments.filter(window.contains))
            let words = wordCount(text)
            if let language = dominantLanguage(text, words: words, thresholds: thresholds) {
                weight[language, default: 0] += words
            }
        }
        return weight.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key)
    }

    static func assess(
        _ segments: [TimestampedSegment],
        in span: QualitySpan,
        speech: [SpeechRegion]?,
        meetingLanguages: Set<String>,
        thresholds: Thresholds = Thresholds(),
    ) -> SpanAssessment {
        let inSpan = segments.filter(span.contains)
        let text = joinedText(inSpan)
        let words = wordCount(text)
        let speechSeconds = speech.map { overlap(of: $0, with: span) }
        let language = dominantLanguage(text, words: words, thresholds: thresholds)

        var flags = SpanFlags()
        if let speechSeconds, speechSeconds >= thresholds.minSpeechSeconds {
            flags.speechWithoutWords = Double(words) / speechSeconds < thresholds.minWordsPerSpeechSecond
        }
        if let language, !meetingLanguages.isEmpty {
            flags.wrongLanguage = !meetingLanguages.contains(language)
        }
        flags.repetitionLoop = hasRepetitionLoop(text, thresholds: thresholds)

        let meanConfidence = confidenceStats(inSpan, thresholds: thresholds)
        if let stats = meanConfidence {
            flags.lowConfidence = stats.mean < thresholds.lowMeanConfidence
            flags.lowConfidenceShare = stats.lowShare >= thresholds.lowConfidenceDurationShare
        }
        return SpanAssessment(
            span: span, speechSeconds: speechSeconds, words: words, language: language,
            meanConfidence: meanConfidence?.mean, flags: flags,
        )
    }

    /// Duration-weighted mean confidence of the scored segments, and the share
    /// of their duration below `lowSegmentConfidence`. Nil when no segment
    /// carries a confidence (WhisperKit output).
    static func confidenceStats(_ segments: [TimestampedSegment],
                                thresholds: Thresholds) -> (mean: Float, lowShare: Double)? {
        var total: Double = 0
        var weighted: Double = 0
        var low: Double = 0
        for segment in segments {
            guard let confidence = segment.confidence else { continue }
            let duration: Double = max(segment.end - segment.start, 0.01)
            total += duration
            weighted += Double(confidence) * duration
            if confidence < thresholds.lowSegmentConfidence { low += duration }
        }
        guard total > 0 else { return nil }
        return (Float(weighted / total), low / total)
    }

    /// Consecutive failing windows merged into runs, one fallback decode each.
    static func failingRuns(_ assessments: [SpanAssessment]) -> [[SpanAssessment]] {
        var runs: [[SpanAssessment]] = []
        var current: [SpanAssessment] = []
        for assessment in assessments {
            if assessment.flags.fails {
                current.append(assessment)
            } else if !current.isEmpty {
                runs.append(current)
                current = []
            }
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }

    // MARK: - Choice and merge

    enum Choice: String, Codable {
        case primary
        case fallback
    }

    /// Which version of a span to keep. When both fail, the less severe one;
    /// the primary wins ties, being the engine the person chose. Word count is
    /// deliberately not a tie-break: text invented over noise is always wordy.
    static func choose(primary: SpanAssessment, fallback: SpanAssessment) -> Choice {
        if !primary.flags.fails { return .primary }
        if !fallback.flags.fails { return .fallback }
        return fallback.flags.severity < primary.flags.severity ? .fallback : .primary
    }

    /// `span` widened to the edges of every primary segment it cuts through.
    /// The engines split sentences in different places; replacing a window
    /// without widening keeps the primary's half of a sentence that crosses
    /// the edge next to the fallback's whole one, and the words appear twice.
    static func expand(_ span: QualitySpan, toCover primary: [TimestampedSegment]) -> QualitySpan {
        let crossing = primary.filter(span.intersects)
        return QualitySpan(
            start: min(span.start, crossing.map(\.start).min() ?? span.start),
            end: max(span.end, crossing.map(\.end).max() ?? span.end),
        )
    }

    /// The primary transcript with each replaced span's segments swapped for
    /// the fallback's, ordered by start time. Pass spans already widened with
    /// `expand`: every primary segment touching a replaced span is dropped.
    static func merge(primary: [TimestampedSegment],
                      replacements: [(span: QualitySpan, segments: [TimestampedSegment])]) -> [TimestampedSegment] {
        let spans = replacements.map(\.span)
        let kept = primary.filter { segment in !spans.contains { $0.intersects(segment) } }
        // Widened spans of neighbouring windows overlap, so the same fallback
        // segment can arrive twice: keep the first copy.
        var seen = Set<String>()
        var added: [TimestampedSegment] = []
        for replacement in replacements {
            for segment in replacement.segments where replacement.span.contains(segment) {
                if seen.insert("\(segment.start)|\(segment.end)|\(segment.text)").inserted { added.append(segment) }
            }
        }
        return (kept + added).sorted { $0.start < $1.start }
    }

    // MARK: - Text helpers

    static func joinedText(_ segments: [TimestampedSegment]) -> String {
        segments.map(\.text).joined(separator: " ")
    }

    static func words(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    static func wordCount(_ text: String) -> Int {
        words(text).count
    }

    static func dominantLanguage(_ text: String, words: Int, thresholds: Thresholds) -> String? {
        guard words >= thresholds.languageMinWords else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let (language, probability) = recognizer.languageHypotheses(withMaximum: 1).first,
              probability >= thresholds.languageMinProbability else { return nil }
        return language.rawValue
    }

    /// True when some n-gram (2...repetitionMaxN words) repeats back to back at
    /// least `repetitionMinRepeats` times, or a single word `singleWordMinRepeats` times.
    static func hasRepetitionLoop(_ text: String, thresholds: Thresholds) -> Bool {
        let tokens = words(text)
        for n in 1 ... max(1, thresholds.repetitionMaxN) {
            let needed = n == 1 ? thresholds.singleWordMinRepeats : thresholds.repetitionMinRepeats
            guard tokens.count >= n * needed else { continue }
            var index = 0
            while index + n * needed <= tokens.count {
                let gram = tokens[index ..< index + n]
                var repeats = 1
                var next = index + n
                while next + n <= tokens.count, tokens[next ..< next + n] == gram {
                    repeats += 1
                    next += n
                }
                if repeats >= needed { return true }
                index += 1
            }
        }
        return false
    }

    static func overlap(of regions: [SpeechRegion], with span: QualitySpan) -> TimeInterval {
        regions.reduce(0) { total, region in
            total + max(0, min(region.end, span.end) - max(region.start, span.start))
        }
    }
}
