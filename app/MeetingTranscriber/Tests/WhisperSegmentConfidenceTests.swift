@testable import MeetingTranscriber
import XCTest

final class WhisperSegmentConfidenceTests: XCTestCase {
    func testConfidentSpeechScoresHigh() {
        XCTAssertGreaterThan(WhisperKitEngine.confidence(avgLogprob: -0.15, noSpeechProb: 0.02), 0.8)
    }

    func testHallucinationScoresLow() {
        // Typical Whisper hallucination over noise: low token probability.
        XCTAssertLessThan(WhisperKitEngine.confidence(avgLogprob: -1.1, noSpeechProb: 0.1), 0.4)
        // Fluent text but the model thinks the window held no speech.
        XCTAssertLessThan(WhisperKitEngine.confidence(avgLogprob: -0.2, noSpeechProb: 0.7), 0.3)
    }

    func testNonFiniteScoresAreZero() {
        XCTAssertEqual(WhisperKitEngine.confidence(avgLogprob: -.infinity, noSpeechProb: 0), 0)
        XCTAssertEqual(WhisperKitEngine.confidence(avgLogprob: .nan, noSpeechProb: 0), 0)
    }
}
