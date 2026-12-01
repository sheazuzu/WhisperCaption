@preconcurrency import AVFoundation
import Foundation
import OSLog

/// Captures the microphone via AVAudioEngine and emits 16 kHz mono Float32
/// PCM chunks — exactly the format WhisperKit expects on `transcribe(audioArray:)`.
///
/// Native input format is whatever the device provides (often 48 kHz Float32).
/// We resample to 16 kHz mono Float32 on the fly via AVAudioConverter.
enum MicCaptureError: Error {
    case voiceProcessingUnavailable(underlying: Error)
    case engineStartFailed(underlying: Error)
    case converterUnavailable
    case alreadyRunning
}

enum MicCaptureEvent: Sendable {
    case samples([Float], rms: Float)      // 16 kHz mono Float32 + RMS for VU meter
    case error(MicCaptureError)
}

nonisolated final class MicCapture: @unchecked Sendable {

    private let log = Log.MicCapture
    private let stateQueue = DispatchQueue(label: "meetandnote.mic-capture.state")

    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private var continuation: AsyncStream<MicCaptureEvent>.Continuation?
    private var isRunning = false
    private var emitCount: Int = 0
    private var inputSink: AVAudioSinkNode?
    /// Registered on first `start()`; fires when AVAudioEngine restarts
    /// itself after a device change (headset plugged/unplugged, AirPods
    /// connect, default input switched). Removed in `deinit`.
    private var configChangeObserver: NSObjectProtocol?

    let events: AsyncStream<MicCaptureEvent>

    init() {
        var localContinuation: AsyncStream<MicCaptureEvent>.Continuation!
        self.events = AsyncStream(MicCaptureEvent.self, bufferingPolicy: .unbounded) { c in
            localContinuation = c
        }
        self.continuation = localContinuation
    }

    /// Optional UID of the audio input device the user picked from the dropdown.
    /// nil = follow system default.
    private var preferredInputUID: String?

    func setPreferredInput(uid: String?) {
        stateQueue.sync { self.preferredInputUID = uid }
    }

    func start() throws {
        try stateQueue.sync {
            guard !isRunning else { throw MicCaptureError.alreadyRunning }

            let input = engine.inputNode

            // Pin the input device to the user's choice if one was set.
            // If `preferredInputUID` is nil (follow system default), we do
            // NOT call AudioUnitSetProperty — letting AVAudioEngine pick
            // the current default is important for headset switching: when
            // the user plugs in wired earbuds or connects AirPods, macOS
            // reroutes the default input and we automatically follow,
            // instead of being stuck on whatever device was default at
            // app launch.
            //
            // When the user DID pick a specific device but that device is
            // no longer present (headset unplugged, Bluetooth disconnected),
            // we fall back to the system default instead of failing — the
            // VU would otherwise sit dead at zero with no explanation.
            pinInputDevice(input)

            // Voice processing on macOS 26 produces a 3-channel input that
            // appears to silently break tap delivery on some devices.
            // Disabled here for stability; speaker bleed-through into mic
            // is accepted until VP can be re-introduced with proper multi-
            // channel handling.
            log.info("voice processing: DISABLED")

            // For non-VP path, we tap the bus's output format directly.
            // Note: do NOT use `inputFormat(forBus:)` — after voice processing
            // the two diverge and a tap installed with the input format
            // silently swallows every buffer.
            let tapFormat = input.outputFormat(forBus: 0)
            log.info("mic input format(0)=\(input.inputFormat(forBus: 0)) outputFormat(0)=\(tapFormat)")

            // Whisper wants 16 kHz mono Float32 (non-interleaved is fine; one channel).
            guard let targetFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 16_000,
                channels: 1,
                interleaved: false
            ), let conv = AVAudioConverter(from: tapFormat, to: targetFormat) else {
                throw MicCaptureError.converterUnavailable
            }
            // Do NOT switch to `AVSampleRateConverterAlgorithm_Mastering` here.
            // Mic taps deliver one buffer per callback with a one-shot
            // input block (we supply that buffer, then return `.noDataNow`).
            // Mastering has multi-buffer look-ahead and never accumulates
            // enough input under that pattern — every `convert(...)` returns
            // 0 frames and the VU stays dead. The default algorithm is
            // low-latency and is what we want for real-time mic capture.
            // `SystemCapture` can use Mastering because its CoreAudio path
            // pumps a continuous PCM stream where the converter sees enough
            // forward input to flush.
            self.converter = conv

            installTap(input: input, tapFormat: tapFormat, converter: conv, target: targetFormat)
            connectSink(input: input, tapFormat: tapFormat)

            engine.prepare()
            do {
                try engine.start()
                isRunning = true
                log.info("mic capture started, tap format = \(tapFormat)")
            } catch {
                input.removeTap(onBus: 0)
                throw MicCaptureError.engineStartFailed(underlying: error)
            }

            // Register once: the engine stops itself and posts
            // `.AVAudioEngineConfigurationChange` whenever the input
            // device topology changes. Without this, a mid-session
            // headset switch left the tap silent until the next Start.
            installConfigurationChangeObserver()
        }
    }

    // MARK: - Device pinning

    /// Must run on stateQueue. Applies the user's pinned input device if
    /// it is (still) present; otherwise lets the engine follow the system
    /// default — so headset switches reroute us automatically instead of
    /// pinning whatever was default at launch.
    private func pinInputDevice(_ input: AVAudioInputNode) {
        if let uid = preferredInputUID, !uid.isEmpty {
            if let deviceID = AudioDevices.deviceID(forUID: uid, direction: .input),
               let inputAU = input.audioUnit {
                var dev = deviceID
                let err = AudioUnitSetProperty(
                    inputAU,
                    kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global,
                    0,
                    &dev,
                    UInt32(MemoryLayout<AudioDeviceID>.size)
                )
                if err != noErr {
                    log.error("could not set mic device to \(uid, privacy: .public) (err=\(err)) — falling back to system default")
                } else {
                    let transport = AudioDevices.transportType(for: deviceID)
                    let kind: String
                    if AudioDevices.isBluetooth(transport) {
                        kind = "bluetooth"
                    } else if transport == kAudioDeviceTransportTypeBuiltIn {
                        kind = "builtin"
                    } else if transport == kAudioDeviceTransportTypeUSB {
                        kind = "usb"
                    } else {
                        kind = "transport=\(transport)"
                    }
                    log.info("mic pinned to user-selected device: \(uid, privacy: .public) [\(kind, privacy: .public)]")
                }
            } else {
                // User's remembered pick is gone (unplugged / disconnected).
                // Leave `preferredInputUID` cached so the next start can
                // re-apply it if the device comes back, but let this run
                // use whatever macOS currently considers default.
                log.info("mic preferred device \(uid, privacy: .public) not present — using system default")
            }
        } else {
            // No pinned device → follow system default. Log which device
            // that resolves to so unexpected sources (e.g. a virtual
            // audio driver) are visible in the logs.
            if let defID = AudioDevices.defaultDeviceID(for: .input) {
                let transport = AudioDevices.transportType(for: defID)
                log.info("mic following system default (device id=\(defID), transport=\(transport))")
            } else {
                log.info("mic following system default (no default resolved)")
            }
        }
    }

    // MARK: - Tap / sink plumbing

    /// Must run on stateQueue. Installs the PCM tap with the given
    /// converter wiring; shared by `start()` and the
    /// configuration-change rebuild so both paths produce identical
    /// plumbing.
    private func installTap(
        input: AVAudioInputNode,
        tapFormat: AVAudioFormat,
        converter: AVAudioConverter,
        target: AVAudioFormat
    ) {
        let cont = continuation
        let tapLog = log
        var tapCallCount = 0
        input.installTap(
            onBus: 0,
            bufferSize: 4096,
            format: tapFormat
        ) { [weak self] buffer, _ in
            tapCallCount += 1
            if tapCallCount == 1 {
                tapLog.info("mic TAP first call: frames=\(buffer.frameLength) format=\(buffer.format)")
            }
            guard let self else { return }
            self.convertAndEmit(buffer: buffer, converter: converter, target: target, continuation: cont)
        }
    }

    /// Must run on stateQueue. Without a node connected downstream of
    /// inputNode, AVAudioEngine on macOS keeps the input HAL bus dormant:
    /// `engine.start()` returns success, the tap is installed, but its
    /// callback never fires. A no-op AVAudioSinkNode anchors the graph so
    /// the engine engages the HAL input. The sink swallows samples and
    /// produces no output (no speaker feedback). Reuses the already
    /// attached sink on rebuild instead of piling up new nodes.
    private func connectSink(input: AVAudioInputNode, tapFormat: AVAudioFormat) {
        if let sink = inputSink {
            engine.connect(input, to: sink, format: tapFormat)
        } else {
            let sink = AVAudioSinkNode { _, _, _ in noErr }
            engine.attach(sink)
            engine.connect(input, to: sink, format: tapFormat)
            inputSink = sink
        }
    }

    // MARK: - Configuration changes (device hot-switch)

    /// Registered once from `start()`. The notification arrives on an
    /// arbitrary thread; the handler hops onto stateQueue.
    private func installConfigurationChangeObserver() {
        guard configChangeObserver == nil else { return }
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }
        log.info("mic configuration-change observer installed")
    }

    private func handleConfigurationChange() {
        // async (not sync): the notifier thread should never block on our
        // engine restart. A change racing Stop simply no-ops via the
        // isRunning re-check inside.
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.rebuildAfterConfigurationChange()
        }
    }

    /// AVAudioEngine stopped itself because the input topology changed
    /// (default device switched, headset plugged/unplugged, AirPods
    /// connected). The old tap + converter were built for the departed
    /// device's format — rebuild both so capture keeps following the
    /// system default mid-session instead of going silently dead until
    /// the next Start. Must run on stateQueue.
    private func rebuildAfterConfigurationChange() {
        guard isRunning else { return }
        let input = engine.inputNode
        log.info("mic engine configuration change — rebuilding tap")

        // Take the engine down before touching formats / connections.
        input.removeTap(onBus: 0)
        engine.stop()
        engine.disconnectNodeOutput(input, bus: 0)

        // The user's pinned device may be the one that just (re)appeared.
        pinInputDevice(input)

        let tapFormat = input.outputFormat(forBus: 0)
        log.info("mic new tap format after configuration change = \(tapFormat)")

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ), let conv = AVAudioConverter(from: tapFormat, to: targetFormat) else {
            continuation?.yield(.error(.converterUnavailable))
            return
        }
        self.converter = conv

        installTap(input: input, tapFormat: tapFormat, converter: conv, target: targetFormat)
        connectSink(input: input, tapFormat: tapFormat)

        engine.prepare()
        do {
            try engine.start()
            log.info("mic tap rebuilt after configuration change")
        } catch {
            continuation?.yield(.error(.engineStartFailed(underlying: error)))
        }
    }

    func stop() {
        stateQueue.sync {
            guard isRunning else { return }
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            if let sink = inputSink {
                engine.detach(sink)
                inputSink = nil
            }
            isRunning = false
            log.info("mic capture stopped")
        }
        continuation?.finish()
    }

    deinit {
        stop()
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Conversion

    private func convertAndEmit(
        buffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        target: AVAudioFormat,
        continuation: AsyncStream<MicCaptureEvent>.Continuation?
    ) {
        let ratio = target.sampleRate / buffer.format.sampleRate
        let outCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 1024)
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: outCapacity) else {
            return
        }

        var supplied = false
        var convError: NSError?
        let status = converter.convert(to: outBuffer, error: &convError) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return buffer
        }

        if status == .error {
            if let convError {
                continuation?.yield(.error(.engineStartFailed(underlying: convError)))
            }
            return
        }

        let frames = Int(outBuffer.frameLength)
        guard frames > 0, let floatChannel = outBuffer.floatChannelData?[0] else {
            log.error("mic conversion produced 0 frames")
            return
        }

        let samples = Array(UnsafeBufferPointer(start: floatChannel, count: frames))
        let rms = computeRMS(samples)
        emitCount &+= 1
        if emitCount == 1 {
            log.info("mic first emit: \(frames) frames, rms=\(rms)")
        } else if emitCount % 100 == 0 {
            log.info("mic emit tick: count=\(self.emitCount) rms=\(rms)")
        }
        continuation?.yield(.samples(samples, rms: rms))
    }

    private func computeRMS(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for s in samples { sum += s * s }
        return (sum / Float(samples.count)).squareRoot()
    }
}
