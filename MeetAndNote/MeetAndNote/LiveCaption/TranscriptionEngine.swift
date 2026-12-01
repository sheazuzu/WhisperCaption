import Foundation

/// Common surface for any speech-to-text backend (local Whisper, cloud
/// Deepgram, cloud ElevenLabs Scribe). The coordinator (`CaptionStream`)
/// talks only to this protocol, so swapping engines is a matter of
/// constructing a different conformance — no branches in the pump /
/// lifecycle code.
///
/// Constraint: `Actor` so concrete engines can carry mutable state without
/// needing to manually serialize callers; every requirement is implicitly
/// async at the call site.
protocol TranscriptionEngine: Actor {
    /// Languages this engine can transcribe. Lets the UI surface a
    /// capability-driven language picker.
    static var supportedLanguages: [Language] { get }

    /// Caption updates produced by this engine. Consumer iterates this
    /// stream from a single Task; the engine yields interim and final
    /// captions through the same stream (id stays stable for in-place
    /// UI updates of the same bubble).
    nonisolated var captions: AsyncStream<Caption> { get }

    /// Lifecycle events (out of band from captions). Engines without
    /// interesting lifecycle (local Whisper) never yield — the protocol
    /// extension provides a finished stream.
    nonisolated var events: AsyncStream<EngineEvent> { get }

    /// Load whatever the engine needs (model files, network handshake).
    /// May be a no-op. Called once before any `ingest`.
    func prepare() async

    /// Coarse load/health snapshot for the UI. Engines that don't need
    /// loading just return `.ready` immediately.
    func loadStateSnapshot() -> WhisperLoadState

    /// Feed a chunk of 16 kHz mono Float32 PCM samples. Engine decides
    /// when to emit captions; returns immediately.
    func ingest(_ samples: [Float]) async

    /// Reset internal phrase / buffer state without tearing down the
    /// engine itself. Called between sessions.
    func reset()

    /// Tear down: close the captions stream, drop network sockets, etc.
    func close()
}

/// Out-of-band lifecycle events from an engine.
nonisolated enum EngineEvent: Sendable, Hashable {
    /// The transport re-connected after a drop. A new server-side
    /// session means diarization state did not survive — speaker labels
    /// emitted after this event start a fresh numbering namespace and
    /// must not be linked to earlier ones.
    case streamResumed

    /// The engine's local speech detector currently sees speech. Emitted
    /// at a low cadence (roughly 2 Hz) while speech continues, never on
    /// silence. Lets the coordinator hold an open bubble open even when
    /// the engine hasn't produced a caption in a while — a slow local
    /// decode (Whisper medium spends seconds inside one `transcribe()`)
    /// must not be mistaken for the speaker going silent. Engines
    /// without a local VAD simply never emit this.
    case speechActivity
}

extension TranscriptionEngine {
    /// Engines without lifecycle events get an already-finished stream.
    nonisolated var events: AsyncStream<EngineEvent> {
        AsyncStream { $0.finish() }
    }
}
