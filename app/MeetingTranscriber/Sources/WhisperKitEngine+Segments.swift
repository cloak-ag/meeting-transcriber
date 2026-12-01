import Foundation
import WhisperKit

/// Turning WhisperKit's output into transcript segments. Pure, so the failure
/// rules and the hallucination filter can be tested without a model.
extension WhisperKitEngine {
    /// Segments for one file's decode result. WhisperKit catches whatever its
    /// decode throws into the `Result`, so returning `[]` here would report a
    /// model or audio-load error as "Empty transcript". A cancellation stays a
    /// `CancellationError`; a missing result counts as a failure.
    static func segments(from result: Result<[TranscriptionResult], any Error>?) throws -> [TimestampedSegment] {
        guard let result else {
            throw TranscriptionError.transcriptionFailed(
                underlying: WhisperError.transcriptionFailed("the decoder returned no result"),
            )
        }
        do {
            return try filteredSegments(result.get())
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            throw TranscriptionError.transcriptionFailed(underlying: error)
        }
    }

    /// Strip Whisper tokens and drop empty text and consecutive repeats (a
    /// common hallucination). Shared by the file and the live-caption path.
    static func filteredSegments(_ results: [TranscriptionResult]) -> [TimestampedSegment] {
        var segments: [TimestampedSegment] = []
        var lastText = ""
        for segment in results.flatMap(\.segments) {
            let text = stripWhisperTokens(segment.text).trimmingCharacters(in: .whitespaces)
            if text.isEmpty || text == lastText { continue }
            lastText = text
            segments.append(TimestampedSegment(
                start: TimeInterval(segment.start),
                end: TimeInterval(segment.end),
                text: text,
                confidence: confidence(avgLogprob: segment.avgLogprob, noSpeechProb: segment.noSpeechProb),
            ))
        }
        return segments
    }

    /// A 0...1 confidence from Whisper's own scores: the geometric-mean token
    /// probability (`exp(avgLogprob)`), discounted by the chance the window held
    /// no speech. Fluent text invented over noise (a known Whisper failure)
    /// scores low here even when it reads well, which is what lets
    /// `SpanQualityGate` refuse it.
    static func confidence(avgLogprob: Float, noSpeechProb: Float) -> Float {
        guard avgLogprob.isFinite, noSpeechProb.isFinite else { return 0 }
        let tokenProbability = Float(exp(Double(min(avgLogprob, 0))))
        return tokenProbability * (1 - min(max(noSpeechProb, 0), 1))
    }
}
