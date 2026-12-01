import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "FallbackTranscriber")

/// Parakeet first, WhisperKit only where Parakeet's output fails the
/// `SpanQualityGate`: the failing windows are cut out of the track, decoded by
/// WhisperKit, judged by the same gate, and the better version of each window
/// is kept. Everything downstream (diarization, echo handling, VAD remap) sees
/// one `[TimestampedSegment]`, as from any engine.
///
/// A wrapper, not a pipeline stage: the queue keeps calling
/// `transcribeSegments(audioPath:)` on "the engine", so no stage changes.
/// Any failure inside the fallback path keeps the primary transcript.
///
/// See docs/plans/2026-12-01-dual-engine-fallback.md.
@MainActor
final class FallbackTranscribingEngine: TranscribingEngine, StreamingTranscribingEngine {
    let primary: ParakeetEngine
    let fallback: WhisperKitEngine
    var thresholds = SpanQualityGate.Thresholds()
    /// Speech threshold for the VAD that measures speech per window.
    private let vadThreshold: Float
    private var vad: FluidVAD?

    /// Seconds of audio around each re-decoded run, so WhisperKit hears word onsets.
    static let slicePadding: TimeInterval = 1

    init(primary: ParakeetEngine, fallback: WhisperKitEngine, vadThreshold: Float = 0.5) {
        self.primary = primary
        self.fallback = fallback
        self.vadThreshold = vadThreshold
    }

    // MARK: - TranscribingEngine (the primary's surface)

    var modelState: EngineModelState {
        primary.modelState
    }

    var downloadProgress: Double {
        primary.downloadProgress
    }

    var transcriptionProgress: Double {
        primary.transcriptionProgress
    }

    var providesTimestamps: Bool {
        primary.providesTimestamps
    }

    var minimumAudioFrames: Int {
        primary.minimumAudioFrames
    }

    var supportsCaptionLanguageDetection: Bool {
        primary.supportsCaptionLanguageDetection
    }

    func detectLanguage(samples: [Float]) async throws -> CaptionLanguageDetection? {
        // Through the protocol, so an engine that overrides the requirement is used.
        let engine: any TranscribingEngine = primary
        return try await engine.detectLanguage(samples: samples)
    }

    func loadModel() async {
        await primary.loadModel()
    }

    func transcribeSamples(_ samples: [Float]) async throws -> String {
        try await primary.transcribeSamples(samples)
    }

    func transcribeSegments(audioPath: URL) async throws -> [TimestampedSegment] {
        let primarySegments = try await primary.transcribeSegments(audioPath: audioPath)
        do {
            return try await refine(primarySegments, audioPath: audioPath)
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            logger.error("fallback skipped, keeping primary transcript: \(error.localizedDescription, privacy: .public)")
            return primarySegments
        }
    }

    // MARK: - Fallback

    private func refine(_ primarySegments: [TimestampedSegment], audioPath: URL) async throws -> [TimestampedSegment] {
        let started = Date()
        let (samples, sampleRate) = try await AudioMixer.loadAudioAsFloat32(url: audioPath)
        guard sampleRate > 0, !samples.isEmpty else { return primarySegments }
        let duration = Double(samples.count) / Double(sampleRate)

        let speech = await speechRegions(samples)
        let windows = SpanQualityGate.windows(duration: duration, speech: speech, thresholds: thresholds)
        let ranked = SpanQualityGate.rankedMeetingLanguages(primarySegments, windows: windows, thresholds: thresholds)
        let languages = Set(ranked.prefix(2))
        let assessments = windows.map {
            SpanQualityGate.assess(primarySegments, in: $0, speech: speech, meetingLanguages: languages,
                                   thresholds: thresholds)
        }
        let runs = SpanQualityGate.failingRuns(assessments)
        var report = FallbackReport(
            audio: audioPath.lastPathComponent, durationSeconds: duration, vadRan: speech != nil,
            meetingLanguages: languages.sorted(), primary: assessments,
        )
        guard !runs.isEmpty else {
            logger.info("fallback: \(windows.count, privacy: .public) windows, none failed")
            writeReport(report, next: audioPath)
            return primarySegments
        }

        var replacements: [(span: QualitySpan, segments: [TimestampedSegment])] = []
        for (index, run) in runs.enumerated() {
            try Task.checkCancellation()
            // swiftlint:disable:next force_unwrapping
            let window = QualitySpan(start: run.first!.span.start, end: run.last!.span.end)
            // Decode everything the replaced windows may grow to (`expand`).
            let runSpan = SpanQualityGate.expand(window, toCover: primarySegments)
            let hint = languageHint(for: runSpan, assessments: assessments, ranked: ranked)
            let decoded = try await decodeWithFallback(
                samples: samples, sampleRate: sampleRate, span: runSpan, duration: duration,
                languageHint: hint, index: index,
            )
            for primaryAssessment in run {
                let fallbackAssessment = SpanQualityGate.assess(
                    decoded, in: primaryAssessment.span, speech: speech, meetingLanguages: languages,
                    thresholds: thresholds,
                )
                let choice = SpanQualityGate.choose(primary: primaryAssessment, fallback: fallbackAssessment)
                report.decisions.append(.init(span: primaryAssessment.span, languageHint: hint,
                                              fallback: fallbackAssessment, choice: choice))
                if choice == .fallback {
                    let replaced = SpanQualityGate.expand(primaryAssessment.span, toCover: primarySegments)
                    replacements.append((replaced, decoded.filter(replaced.contains)))
                }
            }
        }

        let replacedSeconds = replacements.map(\.span.duration).reduce(0, +)
        report.replacedSeconds = replacedSeconds
        report.wallClockSeconds = Date().timeIntervalSince(started)
        writeReport(report, next: audioPath)
        let failing = runs.map(\.count).reduce(0, +)
        logger.info(
            // swiftlint:disable:next line_length
            "fallback: \(windows.count, privacy: .public) windows, \(failing, privacy: .public) failed, \(replacements.count, privacy: .public) replaced (\(Int(replacedSeconds), privacy: .public)s)",
        )
        return SpanQualityGate.merge(primary: primarySegments, replacements: replacements)
    }

    /// VAD speech regions over the whole track; nil when VAD cannot run, which
    /// only turns off the speech-without-words check.
    private func speechRegions(_ samples: [Float]) async -> [SpeechRegion]? {
        do {
            let vad = vad ?? FluidVAD(threshold: vadThreshold)
            self.vad = vad
            return try await vad.detectSpeech(samples: samples).segments
        } catch {
            logger.warning("fallback: VAD unavailable (\(error.localizedDescription, privacy: .public))")
            return nil
        }
    }

    /// The language WhisperKit should decode a run in: a language the person
    /// pinned in Settings wins; then the language of the passing windows on
    /// both sides when they agree (an English stretch inside a Portuguese
    /// call); otherwise the meeting's main language. Forcing one stops
    /// WhisperKit's own detection from drifting on a short slice.
    private func languageHint(for span: QualitySpan, assessments: [SpanAssessment], ranked: [String]) -> String? {
        if let pinned = fallback.language { return pinned }
        let good = assessments.filter { !$0.flags.fails && $0.language != nil }
        let before = good.last { $0.span.end <= span.start }?.language
        let after = good.first { $0.span.start >= span.end }?.language
        if let before, before == after { return before }
        return ranked.first ?? before ?? after
    }

    private func decodeWithFallback(
        samples: [Float], sampleRate: Int, span: QualitySpan, duration: TimeInterval,
        languageHint: String?, index: Int,
    ) async throws -> [TimestampedSegment] {
        let sliceStart = max(0, span.start - Self.slicePadding)
        let sliceEnd = min(duration, span.end + Self.slicePadding)
        let from = Int(sliceStart * Double(sampleRate))
        let to = min(samples.count, Int(sliceEnd * Double(sampleRate)))
        guard to > from else { return [] }
        // In the temp folder, never next to the recording: orphan recovery
        // scans the recordings folder for audio, and a slice left by a crash
        // must not come back as a meeting of its own.
        let sliceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mt-fallback-\(UUID().uuidString)-\(index).wav")
        try AudioMixer.saveWAV(samples: Array(samples[from ..< to]), sampleRate: sampleRate, url: sliceURL)
        defer { try? FileManager.default.removeItem(at: sliceURL) }

        let previousLanguage = fallback.language
        fallback.language = languageHint
        defer { fallback.language = previousLanguage }
        let segments = try await fallback.transcribeSegments(audioPath: sliceURL)
        return segments.map { segment in
            var shifted = segment
            shifted.start += sliceStart
            shifted.end += sliceStart
            return shifted
        }
    }

    /// Reports outlive the job: its audio sits in a temp work dir that is
    /// removed when the job ends.
    static let reportsDir = AppPaths.dataDir.appendingPathComponent("fallback-reports", isDirectory: true)

    private func writeReport(_ report: FallbackReport, next audioPath: URL) {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let name = "\(stamp)_\(audioPath.deletingPathExtension().lastPathComponent).json"
        let url = Self.reportsDir.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: Self.reportsDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try encoder.encode(report).write(to: url, options: .atomic)
        } catch {
            logger.warning("fallback: report not written (\(error.localizedDescription, privacy: .public))")
        }
    }
}

/// What the fallback did on one track, saved next to the track's audio for
/// debugging and threshold tuning. Holds no transcript text.
struct FallbackReport: Codable {
    struct Decision: Codable {
        let span: QualitySpan
        let languageHint: String?
        let fallback: SpanAssessment
        let choice: SpanQualityGate.Choice
    }

    let audio: String
    let durationSeconds: TimeInterval
    let vadRan: Bool
    let meetingLanguages: [String]
    let primary: [SpanAssessment]
    var decisions: [Decision] = []
    var replacedSeconds: TimeInterval = 0
    var wallClockSeconds: TimeInterval = 0
}
