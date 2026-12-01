@testable import MeetingTranscriber
import XCTest

final class SpanQualityGateTests: XCTestCase {
    private let thresholds = SpanQualityGate.Thresholds()

    private func segment(_ start: Double, _ end: Double, _ text: String, confidence: Float? = nil) -> TimestampedSegment {
        TimestampedSegment(start: start, end: end, text: text, confidence: confidence)
    }

    private let portuguese = "hoje vamos revisar o cronograma do projeto e combinar os próximos passos com a equipe"
    private let english = "today we will review the project schedule and agree on the next steps with the team"

    // MARK: - Windows

    func testWindowsCoverTheTrackWithoutGaps() {
        let spans = SpanQualityGate.windows(duration: 100, speech: nil, thresholds: thresholds)
        XCTAssertEqual(spans.first?.start, 0)
        XCTAssertEqual(spans.last?.end, 100)
        for (a, b) in zip(spans, spans.dropFirst()) {
            XCTAssertEqual(a.end, b.start)
        }
    }

    func testShortTrackIsOneWindow() {
        XCTAssertEqual(SpanQualityGate.windows(duration: 40, speech: nil), [QualitySpan(start: 0, end: 40)])
        XCTAssertEqual(SpanQualityGate.windows(duration: 0, speech: nil), [])
    }

    func testWindowCutMovesIntoNearbyPause() {
        let speech = [SpeechRegion(start: 0, end: 27), SpeechRegion(start: 29, end: 70)]
        let spans = SpanQualityGate.windows(duration: 70, speech: speech, thresholds: thresholds)
        XCTAssertEqual(spans.first?.end, 28, "cut lands in the pause at 27–29, not at 30")
    }

    // MARK: - Hard checks

    func testSpeechWithoutWordsFails() {
        let span = QualitySpan(start: 0, end: 30)
        let speech = [SpeechRegion(start: 0, end: 25)]
        let result = SpanQualityGate.assess([segment(1, 2, "ah"), segment(10, 11, "é")], in: span,
                                            speech: speech, meetingLanguages: ["pt"])
        XCTAssertTrue(result.flags.speechWithoutWords)
        XCTAssertTrue(result.flags.fails)
    }

    func testNormalSpeechRatePasses() {
        let span = QualitySpan(start: 0, end: 30)
        let speech = [SpeechRegion(start: 0, end: 10)]
        let text = Array(repeating: portuguese, count: 2).joined(separator: " ")
        let result = SpanQualityGate.assess([segment(0, 10, text)], in: span, speech: speech, meetingLanguages: ["pt"])
        XCTAssertFalse(result.flags.speechWithoutWords)
        XCTAssertFalse(result.flags.fails)
    }

    func testSilenceIsNotFlagged() {
        let result = SpanQualityGate.assess([], in: QualitySpan(start: 0, end: 30),
                                            speech: [SpeechRegion(start: 0, end: 2)], meetingLanguages: ["pt"])
        XCTAssertFalse(result.flags.fails, "under minSpeechSeconds of speech: nothing to judge")
    }

    func testWrongLanguageFails() {
        let german = "heute besprechen wir den zeitplan des projekts und die nächsten schritte mit dem team"
        let result = SpanQualityGate.assess([segment(0, 10, german)], in: QualitySpan(start: 0, end: 30),
                                            speech: nil, meetingLanguages: ["pt", "en"])
        XCTAssertEqual(result.language, "de")
        XCTAssertTrue(result.flags.wrongLanguage)
        XCTAssertTrue(result.flags.fails)
    }

    func testMeetingLanguagesAreTheTopTwo() {
        let segments = [
            segment(0, 10, portuguese), segment(10, 20, portuguese), segment(31, 40, english),
        ]
        let windows = [QualitySpan(start: 0, end: 30), QualitySpan(start: 30, end: 60)]
        XCTAssertEqual(SpanQualityGate.meetingLanguages(segments, windows: windows), ["pt", "en"])
    }

    func testRepetitionLoopFails() {
        let looped = "vamos ver " + Array(repeating: "isso aqui", count: 6).joined(separator: " ")
        XCTAssertTrue(SpanQualityGate.hasRepetitionLoop(looped, thresholds: thresholds))
        XCTAssertFalse(SpanQualityGate.hasRepetitionLoop("não não não, isso não", thresholds: thresholds))
    }

    // MARK: - Soft checks

    func testOneSoftFlagDoesNotFail() {
        let result = SpanQualityGate.assess([segment(0, 10, portuguese, confidence: 0.5)],
                                            in: QualitySpan(start: 0, end: 30), speech: nil, meetingLanguages: ["pt"])
        XCTAssertTrue(result.flags.lowConfidence)
        XCTAssertFalse(result.flags.lowConfidenceShare)
        XCTAssertFalse(result.flags.fails)
    }

    func testTwoSoftFlagsFail() {
        let result = SpanQualityGate.assess([segment(0, 10, portuguese, confidence: 0.2)],
                                            in: QualitySpan(start: 0, end: 30), speech: nil, meetingLanguages: ["pt"])
        XCTAssertEqual(result.flags.softCount, 2)
        XCTAssertTrue(result.flags.fails)
    }

    func testWhisperOutputHasNoConfidenceFlags() {
        let result = SpanQualityGate.assess([segment(0, 10, portuguese)], in: QualitySpan(start: 0, end: 30),
                                            speech: nil, meetingLanguages: ["pt"])
        XCTAssertNil(result.meanConfidence)
        XCTAssertEqual(result.flags.softCount, 0)
    }

    // MARK: - Runs, choice, merge

    func testFailingWindowsMergeIntoRuns() {
        func assessment(_ start: Double, fails: Bool) -> SpanAssessment {
            var flags = SpanFlags()
            flags.repetitionLoop = fails
            return SpanAssessment(span: QualitySpan(start: start, end: start + 30), speechSeconds: nil, words: 10,
                                  language: nil, meanConfidence: nil, flags: flags)
        }
        let runs = SpanQualityGate.failingRuns([
            assessment(0, fails: true), assessment(30, fails: true), assessment(60, fails: false),
            assessment(90, fails: true),
        ])
        XCTAssertEqual(runs.map(\.count), [2, 1])
    }

    func testChooseKeepsPassingPrimaryAndTakesPassingFallback() {
        let span = QualitySpan(start: 0, end: 30)
        var bad = SpanFlags()
        bad.speechWithoutWords = true
        let failing = SpanAssessment(span: span, speechSeconds: 20, words: 2, language: nil, meanConfidence: nil, flags: bad)
        let passing = SpanAssessment(span: span, speechSeconds: 20, words: 50, language: "pt", meanConfidence: nil,
                                     flags: SpanFlags())
        XCTAssertEqual(SpanQualityGate.choose(primary: passing, fallback: failing), .primary)
        XCTAssertEqual(SpanQualityGate.choose(primary: failing, fallback: passing), .fallback)
        XCTAssertEqual(SpanQualityGate.choose(primary: failing, fallback: failing), .primary, "ties keep the primary")
    }

    func testInventedTextDoesNotWinOnWordCount() {
        let span = QualitySpan(start: 0, end: 30)
        var primaryFlags = SpanFlags()
        primaryFlags.speechWithoutWords = true
        var fallbackFlags = SpanFlags()
        fallbackFlags.wrongLanguage = true
        fallbackFlags.lowConfidence = true
        fallbackFlags.lowConfidenceShare = true
        let primary = SpanAssessment(span: span, speechSeconds: 25, words: 10, language: "pt", meanConfidence: 0.96,
                                     flags: primaryFlags)
        let fallback = SpanAssessment(span: span, speechSeconds: 25, words: 37, language: "pl", meanConfidence: 0.38,
                                      flags: fallbackFlags)
        XCTAssertEqual(SpanQualityGate.choose(primary: primary, fallback: fallback), .primary)
    }

    func testOverlappingReplacementsAddEachSegmentOnce() {
        let fallback = [segment(25, 35, "uma vez")]
        let merged = SpanQualityGate.merge(primary: [], replacements: [
            (QualitySpan(start: 0, end: 36), fallback), (QualitySpan(start: 28, end: 60), fallback),
        ])
        XCTAssertEqual(merged.map(\.text), ["uma vez"])
    }

    func testMergeSwapsOnlyTheReplacedSpan() {
        let primary = [segment(0, 5, "a"), segment(31, 35, "bad"), segment(61, 65, "c")]
        let merged = SpanQualityGate.merge(
            primary: primary,
            replacements: [(QualitySpan(start: 30, end: 60), [segment(28, 30.5, "edge"), segment(32, 40, "good")])],
        )
        XCTAssertEqual(merged.map(\.text), ["a", "good", "c"], "a fallback segment whose midpoint is outside the span is dropped")
    }

    func testSentenceCrossingTheEdgeIsNotDuplicated() {
        // Primary sentence 27–33 crosses the window edge at 30; the fallback
        // decoded the same words as one segment 26–32.
        let primary = [segment(0, 10, "antes"), segment(27, 33, "próxima reunião10 horas"), segment(40, 45, "depois")]
        let window = QualitySpan(start: 0, end: 30)
        let replaced = SpanQualityGate.expand(window, toCover: primary)
        XCTAssertEqual(replaced, QualitySpan(start: 0, end: 33))
        let fallback = [segment(1, 9, "antes certo"), segment(26, 32, "próxima reunião às 10 horas")]
        let merged = SpanQualityGate.merge(primary: primary, replacements: [(replaced, fallback.filter(replaced.contains))])
        XCTAssertEqual(merged.map(\.text), ["antes certo", "próxima reunião às 10 horas", "depois"])
    }

    // MARK: - Persistence

    func testSegmentsWithoutConfidenceStillDecode() throws {
        let json = #"{"start":1,"end":2,"text":"oi","speaker":"","suppressed":false}"#
        let decoded = try JSONDecoder().decode(TimestampedSegment.self, from: Data(json.utf8))
        XCTAssertNil(decoded.confidence)
        XCTAssertEqual(decoded.text, "oi")
    }
}
