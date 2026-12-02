import Foundation
import Testing
@testable import MeetAndNote

/// Behaviour tests for `MicVoiceGate` — the local VAD in front of cloud
/// engines on the microphone path. The contract under test:
///   • non-speech is replaced by digital silence, sample-for-sample;
///   • sustained speech opens the gate and the held pre-roll is flushed
///     so word onsets survive;
///   • a short blip (keyboard, single bleed fragment) never opens it;
///   • a noisy room raises the floor but cannot lock the gate open.
@Suite("MicVoiceGate")
struct MicVoiceGateTests {

    private static let chunk = 1365   // ≈ 85 ms at 16 kHz, typical mic tap chunk
    private static let rate: Double = 16_000

    private func tone(_ amplitude: Float, count: Int = chunk) -> [Float] {
        [Float](repeating: amplitude, count: count)
    }

    /// Number of non-zero samples in `out`, ignoring which chunk they
    /// arrived in (pre-roll flush can make one output longer than a chunk).
    private func nonzero(_ chunks: [[Float]]) -> Int {
        chunks.reduce(0) { $0 + $1.filter { $0 != 0 }.count }
    }

    @Test("silence never opens the gate and yields no audio")
    func silenceStaysClosed() {
        var gate = MicVoiceGate()
        var total = 0
        for _ in 0..<100 {
            let out = gate.process([Float](repeating: 0, count: Self.chunk))
            total += nonzero([out])
        }
        #expect(!gate.isOpen)
        #expect(total == 0)
    }

    @Test("room tone below the onset floor never opens the gate")
    func roomToneStaysClosed() {
        var gate = MicVoiceGate()
        // 0.002 RMS is a typical laptop-mic noise floor — well under the
        // 0.003 absolute onset and 0.006 adaptive onset at the initial floor.
        for _ in 0..<200 {
            _ = gate.process(tone(0.002))
        }
        #expect(!gate.isOpen)
    }

    @Test("a single loud blip does not open the gate")
    func blipIgnored() {
        var gate = MicVoiceGate()
        var carried = 0
        for i in 0..<20 {
            let out = gate.process(i == 5 ? tone(0.2) : tone(0.001))
            carried += nonzero([out])
        }
        #expect(!gate.isOpen)
        // The blip is held in the pre-roll window, then aged out as zeros.
        #expect(carried == 0)
    }

    @Test("sustained speech opens the gate and carries the onset")
    func speechOpensWithPreRoll() {
        var gate = MicVoiceGate()
        // 300 ms of lead-in room tone that must be preserved on open.
        for _ in 0..<4 { _ = gate.process(tone(0.001)) }
        #expect(!gate.isOpen)

        var carried = 0
        for _ in 0..<10 {
            let out = gate.process(tone(0.1))
            if gate.isOpen { carried += nonzero([out]) }
        }
        #expect(gate.isOpen)
        // At least the speech itself plus some lead-in made it through.
        #expect(carried >= 10 * Self.chunk)
    }

    @Test("gate closes after the hangover once speech stops")
    func closesAfterHangover() {
        var gate = MicVoiceGate()
        for _ in 0..<10 { _ = gate.process(tone(0.1)) }
        #expect(gate.isOpen)

        // Hangover is 0.6 s ≈ 8 chunks of 85 ms; 0.001 is below release.
        for _ in 0..<12 { _ = gate.process(tone(0.001)) }
        #expect(!gate.isOpen)
    }

    @Test("output sample count matches input apart from the held window")
    func timelineStaysContinuous() {
        var gate = MicVoiceGate()
        var inCount = 0
        var outCount = 0
        for i in 0..<400 {
            let s = (i % 40 < 12) ? tone(0.1) : tone(0.001)
            inCount += s.count
            outCount += gate.process(s).count
        }
        let preRoll = Int(16_000 * 0.35)
        #expect(abs(inCount - outCount) <= preRoll)
    }

    @Test("steady noise that trips the cold gate is closed once the floor adapts")
    func steadyNoiseDoesNotHoldGateOpen() {
        var gate = MicVoiceGate()
        // 0.008 RMS is above the cold onset (0.006), so the gate opens at
        // first — then the floor must climb until release (floor × 1.6)
        // passes the noise and the gate shuts again.
        for _ in 0..<12 { _ = gate.process(tone(0.008)) }
        #expect(gate.isOpen)
        // Floor needs to go 0.002 → 0.005 at +1 %/s ≈ 92 s; give it 150 s.
        for _ in 0..<Int(150.0 / 0.085) { _ = gate.process(tone(0.008)) }
        #expect(!gate.isOpen)
        #expect(gate.noiseFloor <= MicVoiceGate.Config().noiseFloorCeiling)
    }

    @Test("reset returns the gate to its cold state")
    func resetClearsState() {
        var gate = MicVoiceGate()
        for _ in 0..<10 { _ = gate.process(tone(0.1)) }
        #expect(gate.isOpen)
        gate.reset()
        #expect(!gate.isOpen)
        #expect(gate.noiseFloor == MicVoiceGate.Config().initialNoiseFloor)
    }
}
