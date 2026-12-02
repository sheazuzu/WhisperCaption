import Foundation

/// Local voice-activity gate for the microphone path of CLOUD engines
/// (Soniox / Deepgram / ElevenLabs / AssemblyAI). WhisperEngine has its
/// own VAD and must not be double-gated.
///
/// Why: cloud engines receive every mic sample verbatim. Room tone, fan,
/// keyboard and breath on a laptop mic are a steady stream of low-level,
/// vaguely voice-like audio, and streaming models resolve that into filler
/// words — the user sees "yeah yeah" in their own bubble without speaking.
/// The gate replaces non-speech with digital silence, which the models
/// reliably transcribe as nothing.
///
/// Mechanics (energy gate with an adaptive noise floor, same model as
/// WhisperEngine's VAD):
///   - `min`-based floor tracking with a slow time-based upward leak.
///   - Hysteresis: speech must exceed floor × `onsetFactor` for
///     `minOnsetSeconds` to OPEN, and only floor × `releaseFactor` to
///     HOLD; the gate closes after `hangoverSeconds` below release.
///   - Pre-roll without added latency: while closed the most recent
///     `preRollSeconds` of real audio is held back (older audio is emitted
///     as zeros). On open the held audio is emitted first, so the onset of
///     the first word is preserved and the sample timeline stays continuous
///     (total samples out == samples in, minus the held window).
nonisolated struct MicVoiceGate: Sendable {

    struct Config: Sendable {
        var sampleRate: Double = 16_000
        /// Digital silence (muted device / speakerphone-guard zeros).
        /// Excluded from floor tracking.
        var absoluteSilenceRMS: Float = 0.0008
        /// Hard lower bounds so a near-zero floor can't make the gate
        /// open on hiss. The onset floor sits above typical laptop fan /
        /// room tone (~0.002–0.004 RMS); the built-in mic's AGC keeps
        /// normal speech well above it.
        var minOnsetRMS: Float = 0.006
        var minReleaseRMS: Float = 0.0018
        var noiseFloorCeiling: Float = 0.02
        var initialNoiseFloor: Float = 0.002
        var onsetFactor: Float = 3.0
        var releaseFactor: Float = 1.6
        /// Relative upward drift of the floor per second.
        var noiseFloorLeakPerSecond: Float = 0.01
        var minOnsetSeconds: Double = 0.12
        var hangoverSeconds: Double = 0.6
        var preRollSeconds: Double = 0.35
    }

    private let config: Config
    private let minOnsetSamples: Int
    private let hangoverSamples: Int
    private let preRollSamples: Int

    private(set) var isOpen = false
    private(set) var noiseFloor: Float
    private var onsetRunSamples = 0
    private var quietRunSamples = 0
    private var held: [Float] = []

    init(config: Config = Config()) {
        self.config = config
        self.noiseFloor = config.initialNoiseFloor
        self.minOnsetSamples = Int(config.sampleRate * config.minOnsetSeconds)
        self.hangoverSamples = Int(config.sampleRate * config.hangoverSeconds)
        self.preRollSamples = max(
            Int(config.sampleRate * config.preRollSeconds),
            Int(config.sampleRate * config.minOnsetSeconds)
        )
    }

    /// Feed one capture chunk; returns the audio to forward to the engine
    /// (may be empty, or longer than the input when pre-roll is flushed).
    mutating func process(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return [] }
        let energy = Self.rms(samples)

        if isOpen {
            let release = max(config.minReleaseRMS, noiseFloor * config.releaseFactor)
            if energy >= release {
                quietRunSamples = 0
            } else {
                quietRunSamples += samples.count
            }
            adaptNoiseFloor(to: energy, sampleCount: samples.count)
            if quietRunSamples >= hangoverSamples {
                isOpen = false
                quietRunSamples = 0
                onsetRunSamples = 0
            }
            return samples
        }

        let onset = max(config.minOnsetRMS, noiseFloor * config.onsetFactor)
        if energy >= onset {
            onsetRunSamples += samples.count
        } else {
            onsetRunSamples = 0
        }
        adaptNoiseFloor(to: energy, sampleCount: samples.count)
        held.append(contentsOf: samples)

        if onsetRunSamples >= minOnsetSamples {
            isOpen = true
            onsetRunSamples = 0
            quietRunSamples = 0
            let out = held
            held.removeAll(keepingCapacity: true)
            return out
        }

        if held.count > preRollSamples {
            let excess = held.count - preRollSamples
            held.removeFirst(excess)
            return [Float](repeating: 0, count: excess)
        }
        return []
    }

    mutating func reset() {
        isOpen = false
        noiseFloor = config.initialNoiseFloor
        onsetRunSamples = 0
        quietRunSamples = 0
        held.removeAll(keepingCapacity: false)
    }

    /// Any quiet chunk pulls the floor down immediately; only the slow
    /// leak raises it. Digital silence is not room noise and is skipped.
    private mutating func adaptNoiseFloor(to energy: Float, sampleCount: Int) {
        guard energy >= config.absoluteSilenceRMS else { return }
        let seconds = Float(Double(sampleCount) / config.sampleRate)
        let leaked = noiseFloor * (1 + config.noiseFloorLeakPerSecond * seconds)
        let tracked = min(energy, leaked)
        noiseFloor = min(max(tracked, config.absoluteSilenceRMS), config.noiseFloorCeiling)
    }

    private static func rms(_ samples: [Float]) -> Float {
        var sum: Float = 0
        for s in samples { sum += s * s }
        return (sum / Float(samples.count)).squareRoot()
    }
}
