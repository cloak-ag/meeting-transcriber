# Dual-engine transcription with per-span fallback

Status: implemented (`FallbackTranscribingEngine`, `SpanQualityGate`). Fork-only
(`cloak-ag/meeting-transcriber`). Differences from this design are listed under
"As built" at the end.

## Goal

Run the fast engine (Parakeet TDT v3) on every track, check its output with cheap,
deterministic checks, and re-transcribe **only the spans that fail** with the
slow engine (WhisperKit large-v3 turbo). Merge per span, keeping the better
version and recording which engine produced it.

Not "race both engines and take the winner": Parakeet decodes a warm 3-minute
clip in ~0.7 s against ~69 s for WhisperKit (incl. model load), so it always wins
a race, and running both at once only makes WhisperKit slower (shared ANE/GPU).

## Why per span, not per meeting

Failures are local. Observed on real recordings:

- WhisperKit dropped ~90 s of speech (output `y`, `o no`, `no`) and drifted into
  Spanish/German on a long Portuguese recording, while the rest was fine.
- Parakeet keeps fillers and fuses digits (`dia8`, `at40,96`) but did not drop
  speech on the same audio.

A whole-meeting verdict would force picking between two partly broken
transcripts. Per-span fallback keeps the good parts of each.

## Where it lives

The transcription stage, `PipelineQueue+Stages.swift`:

- `transcribeTrack(_:canDrop:ctx:engine:)` (dual-source, one call per track)
- `transcribe(...)` single-source path (`engine.transcribeSegments(audioPath:)`,
  around the VAD remap)

Both call `engine.transcribeSegments(audioPath:) -> [TimestampedSegment]`.
The fallback wraps that call, so diarization, echo handling, VAD remap and
everything downstream see the same `[TimestampedSegment]` they see today.

New type, no changes to either engine's public surface beyond confidence:

```swift
/// Primary-engine pass, quality gate, fallback re-decode of failing spans, merge.
@MainActor
struct FallbackTranscriber {
    let primary: any TranscribingEngine      // Parakeet
    let fallback: any TranscribingEngine     // WhisperKit
    let gate: SpanQualityGate
    func transcribeSegments(audioPath: URL, speech: VadSegmentMap?) async throws
        -> (segments: [TimestampedSegment], report: FallbackReport)
}
```

`EngineController` already owns both engines (`whisperKit`, `parakeetEngine`);
it hands both to the queue when the setting is on.

## Spans

A span is a window of the track's timeline, not a single segment (Parakeet
segments are ~20 tokens, too short to judge and too short for Whisper's 30 s
context):

- Window: 30 s, aligned to VAD speech regions where available
  (`FluidVAD.speechRegions`), so a cut never lands mid-utterance.
- Merge adjacent failing windows before re-decoding (one Whisper call per run of
  bad windows, not per window).

## Quality gate (deterministic, no LLM)

Each check yields a flag per span. A span fails if any **hard** flag fires or
two **soft** flags fire.

| Check | Signal | Kind | Initial threshold |
|---|---|---|---|
| Speech without words | VAD speech seconds in span vs. words emitted | hard | speech ≥ 5 s and < 0.8 words/s of speech |
| Wrong language / script | Language ID of span text vs. meeting language set | hard | span language ∉ {meeting's top-2 languages} |
| Repetition loop | longest repeated n-gram (n = 2…6) | hard | same n-gram ≥ 4× consecutively |
| Low confidence | mean of Parakeet `TokenTiming.confidence` over span | soft | < 0.55 |
| Low-confidence run | longest run of tokens with confidence < 0.4 | soft | ≥ 8 tokens |
| Fused tokens | digits glued to words (`dia8`, `at40,96`) | none | not a fallback trigger; fixed by a text normalizer instead |

Notes:

- **Confidence**: FluidAudio already returns per-token `confidence`
  (`TokenTiming`, `AsrTypes.swift`), but `ParakeetTokenGrouping` drops it when
  grouping into `TimestampedSegment`. Keep it: add an optional
  `confidence: Float?` to `TimestampedSegment` (decode with `decodeIfPresent`,
  as `suppressed` does, so persisted naming data stays readable).
- **Meeting language set**: the most frequent languages over all spans
  (`NLLanguageRecognizer` on span text, Latin-script only). Robust to a meeting
  that mixes Portuguese and English.
- **Words per speech-second**: Portuguese/English conversational speech runs
  ~2–3 words/s; 0.8 leaves room for slow speakers and pauses VAD misses.
- Thresholds are starting points; tune them with the evaluation harness below.

## Fallback decode

For each run of failing spans:

1. Slice the track's 16 kHz file to `[start − 1 s, end + 1 s]` into the job's
   work dir (pad so Whisper sees word onsets).
2. `fallback.transcribeSegments(audioPath:)` on the slice; shift timestamps by
   the slice start.
3. Run the same gate on the fallback output.

Model lifecycle: WhisperKit loads only when at least one span fails, and is
released after the job when `unloadModelsWhenIdle` is on (existing behaviour).

## Merge

Per failing span:

- Fallback passes the gate, primary does not → take fallback.
- Both fail → take the one with fewer hard flags; tie → more words per speech
  second; still tied → primary.
- Both pass (fallback ran because of soft flags only) → take fallback.

Clip segments to the span, drop the other engine's segments in that window, and
re-sort by `start`. Diarization runs after this, on the merged segments, exactly
as today.

## Optional LLM tie-break (off by default)

When both versions of a span fail and differ substantially, the notes provider
can be asked to pick. Off by default: it spends provider usage, and the
deterministic tie-break above is usually enough.

## Surface

- Setting (Transcription tab): **Fallback engine**: Off / WhisperKit.
  Default WhisperKit when the primary engine is Parakeet. UserDefaults key
  `transcriptionFallbackEngine`.
- Job warnings: "Re-transcribed N spans (M:SS) with WhisperKit" when any span
  fell back.
- `stage_timing.jsonl`: new stage `fallbackTranscribing` with seconds and span
  count, so the per-engine averages stay comparable.
- `FallbackReport` saved next to the segments as `<name>_fallback.json`
  (spans, flags, engine chosen) for debugging and threshold tuning.

## Evaluation harness

`tools/` script over local recordings (never committed; recordings stay on disk):

- For each recording: run Parakeet only, WhisperKit only, fallback mode.
- Report per mode: wall-clock, spans flagged, words per speech-second, language
  drift spans, repetition spans. Optional: compare against a hand-corrected
  reference for a few minutes of audio to get a WER.
- Use it to set the thresholds before turning the feature on by default.

## Tests

- `SpanQualityGate`: table tests per check (silent span, wrong-language text,
  repetition loop, low-confidence run, clean span).
- Merge: fixture segment lists for each merge rule, including boundary clipping.
- `FallbackTranscriber` with stub engines (both engines already have DEBUG
  overrides for file transcription): a stub primary that drops a window must
  trigger exactly one fallback call for that window.
- `TimestampedSegment` decode of old JSON without `confidence`.

## Build prerequisite

`main` does not compile with Xcode 26.0.1 / Swift 6.2
(`Notification+SettingsWindow.swift`: main-actor-isolated `NSWindow.identifier`
read from a nonisolated context). Upstream CI builds with Xcode 27.2. Install
Xcode 27.x before starting; do not patch upstream files to fit the old toolchain.

## As built (2026-12-01)

- A wrapper engine (`FallbackTranscribingEngine`) instead of a pipeline stage:
  `EngineController.activeTranscriptionEngine` returns it when the engine is
  Parakeet and **Re-check weak passages with Whisper** is on (default on). No
  queue stage changed. It runs VAD over the whole track itself.
- Replaced windows are widened to the edges of the Parakeet segments they cut
  through (`SpanQualityGate.expand`), and overlapping replacements are deduped;
  otherwise a sentence crossing a window edge appeared twice.
- Choice when both versions fail: lower severity (hard flags x2 + soft flags)
  wins, ties keep Parakeet. Words per second is not a tie-break: Whisper text
  invented over noise is always wordy and won with it in testing.
- WhisperKit segments carry a confidence, `exp(avgLogprob) * (1 - noSpeechProb)`,
  so invented text gets soft flags too.
- Language hint for WhisperKit: the pinned Settings language, else the passing
  neighbours' language when both sides agree, else the meeting's main language.
- Reports: `~/Library/Application Support/MeetingTranscriber/fallback-reports/`
  (the job's work dir is deleted when it ends). No transcript text in them.
- Verified end to end on a 5-minute Portuguese clip with 30 s of reversed speech
  spliced in: the reversed span keeps Parakeet (WhisperKit returned nothing in the
  forced language), an under-transcribed real span is replaced (9 -> 25 words),
  no duplicated text, a few seconds of overhead with WhisperKit warm.
- Not run: the repo test suite (needs Xcode 27). `SpanQualityGateTests` were run
  in a standalone package against the same source file (19/19).
