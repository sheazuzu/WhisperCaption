import AudioToolbox
@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import OSLog

/// Captures system audio (everything other apps are playing) using
/// CoreAudio Process Taps (`AudioHardwareCreateProcessTap`), available on
/// macOS 14.4+. ScreenCaptureKit's audio path is broken on macOS 15+:
/// callbacks just never fire. The Process Tap API works, doesn't require
/// Screen Recording permission (uses `NSAudioCaptureUsageDescription`), and
/// is the basis of the `AudioCap-pattern` capture used elsewhere in macOS.
///
/// Pipeline:
///   1. Build a `CATapDescription` for a system-wide stereo tap, excluding
///      our own process so we don't loopback ourselves.
///   2. `AudioHardwareCreateProcessTap` → tap object.
///   3. `AudioHardwareCreateAggregateDevice` referencing the tap.
///   4. `AudioDeviceCreateIOProcIDWithBlock` to get realtime input callbacks.
///   5. In the callback: wrap the AudioBufferList in an AVAudioPCMBuffer
///      (no copy), convert to 16 kHz mono Float32, emit through AsyncStream.
enum SystemCaptureError: Error {
    case tapCreationFailed(OSStatus)
    case aggregateDeviceCreationFailed(OSStatus)
    case ioProcCreationFailed(OSStatus)
    case startFailed(OSStatus)
    case alreadyRunning
    case formatUnavailable
    case streamDescriptionUnavailable(OSStatus)
    case defaultOutputUnavailable(OSStatus)
    case ourProcessIDUnavailable(OSStatus)
    /// Rebuilding the aggregate after an output-device switch failed —
    /// the tap itself is fine, but no audio can flow until the rebuild
    /// succeeds or the user restarts capture. Surfaced through the event
    /// stream so the HUD stops showing a silently dead "running" state.
    case rebuildFailed(underlying: Error)
}

enum SystemCaptureEvent: Sendable {
    case samples([Float], rms: Float)
    case error(SystemCaptureError)
}

nonisolated final class SystemCapture: @unchecked Sendable {

    private let log = Log.SystemCapture
    private let stateQueue = DispatchQueue(label: "meetandnote.system-capture.state")
    private let ioQueue = DispatchQueue(label: "meetandnote.system-capture.io", qos: .userInitiated)
    private let listenerQueue = DispatchQueue(label: "meetandnote.system-capture.listener")

    // CoreAudio handles
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var tapUUIDString: String = ""
    private var aggregateID: AudioObjectID = kAudioObjectUnknown
    private var procID: AudioDeviceIOProcID?
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?

    /// Optional UID of an output device the user selected from the dropdown.
    /// nil = follow system default (and auto-rebuild on switch via the listener).
    private var preferredOutputUID: String?

    func setPreferredOutput(uid: String?) {
        stateQueue.sync { self.preferredOutputUID = uid }
    }

    // Audio conversion.
    //
    // The IO callback runs on `ioQueue`; `start()` / `rebuildAggregate()`
    // install the pipeline from other threads. The old code let both
    // sides touch `sourceFormat` / `converter` / `targetFormat` directly —
    // a data race the compiler couldn't see behind `@unchecked Sendable`
    // (a read racing the rebuild's write could feed new-format audio
    // through the stale converter). All access now goes through
    // `pipelineLock`; the critical sections are a pointer read/write,
    // cheap enough for a realtime callback.
    private struct AudioPipeline {
        let sourceFormat: AVAudioFormat
        let converter: AVAudioConverter
        let targetFormat: AVAudioFormat
    }
    private let pipelineLock = NSLock()
    private var pipeline: AudioPipeline?
    /// Log-once flag for the IO callback. Guarded by `pipelineLock`
    /// alongside the pipeline it reports on.
    private var firstCallback = true

    /// Swap in the conversion pipeline (resets the log-once flag). Called
    /// from `start()` and `rebuildAggregate()`.
    private func installPipeline(_ newPipeline: AudioPipeline) {
        pipelineLock.lock()
        pipeline = newPipeline
        firstCallback = true
        pipelineLock.unlock()
    }

    private func removePipeline() {
        pipelineLock.lock()
        pipeline = nil
        pipelineLock.unlock()
    }

    private func currentPipeline() -> AudioPipeline? {
        pipelineLock.lock()
        defer { pipelineLock.unlock() }
        return pipeline
    }

    /// Returns the current pipeline and atomically consumes the
    /// log-once flag. Called from the IO callback.
    private func pipelineForCallback() -> (AudioPipeline, Bool)? {
        pipelineLock.lock()
        defer { pipelineLock.unlock() }
        guard let current = pipeline else { return nil }
        let isFirst = firstCallback
        if firstCallback { firstCallback = false }
        return (current, isFirst)
    }

    // MARK: Batched emission
    //
    // The IO callback fires every ~10 ms (512 frames @ 48 kHz). Emitting
    // each one separately meant ~100 conversions, AVAudioPCMBuffer
    // allocations and AsyncStream yields per second, each handing the
    // Mastering resampler a sliver of input. We stage the raw tap bytes
    // and convert + emit once per ~100 ms — an order of magnitude less
    // per-chunk work, and the resampler finally sees real look-ahead.
    //
    // ioQueue-confined: only the IO callback and `flushStagedAudio` (run
    // under `ioQueue.sync` from stop/rebuild) touch this state.
    private var stagedBytes = Data()
    private var stagedFrames: AVAudioFrameCount = 0
    /// Target duration of one emitted chunk.
    private static let emitChunkSeconds: Double = 0.1

    private var continuation: AsyncStream<SystemCaptureEvent>.Continuation?
    private var isRunning = false

    let events: AsyncStream<SystemCaptureEvent>

    init() {
        var localContinuation: AsyncStream<SystemCaptureEvent>.Continuation!
        self.events = AsyncStream(SystemCaptureEvent.self, bufferingPolicy: .unbounded) { c in
            localContinuation = c
        }
        self.continuation = localContinuation
    }

    func start() async throws {
        let alreadyRunning: Bool = stateQueue.sync { self.isRunning }
        guard !alreadyRunning else { throw SystemCaptureError.alreadyRunning }

        // 1) Build the tap description.
        // We use the global stereo tap and exclude OUR process so the captions
        // for system audio don't include our own (silent) playback.
        let myPID = ProcessInfo.processInfo.processIdentifier
        let myAudioObjectID = (try? Self.translatePIDToAudioObject(pid: myPID)) ?? kAudioObjectUnknown
        let excludeList: [AudioObjectID] = myAudioObjectID != kAudioObjectUnknown ? [myAudioObjectID] : []

        let tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: excludeList)
        let tapUUID = UUID()
        tapDescription.uuid = tapUUID
        // Force mono mixdown at the tap level. AVAudioConverter does NOT do a
        // proper L+R average for stereo→mono on its own — it tends to pick
        // one channel. By asking the tap itself for mono we avoid that pitfall
        // entirely; it produces a single L+R mixed channel.
        tapDescription.isMono = true
        tapDescription.isMixdown = true
        // muteBehavior left at default (unmuted) — system audio keeps playing
        // for the user normally while we tap it.

        // 2) Create the tap.
        var tapID: AudioObjectID = kAudioObjectUnknown
        let tapErr = AudioHardwareCreateProcessTap(tapDescription, &tapID)
        guard tapErr == noErr else {
            throw SystemCaptureError.tapCreationFailed(tapErr)
        }
        log.info("created system process tap id=\(tapID)")

        // 3) Read the format the tap will deliver and build the
        // conversion pipeline for it.
        let pipeline: AudioPipeline
        do {
            pipeline = try makePipeline(tapID: tapID)
        } catch {
            AudioHardwareDestroyProcessTap(tapID)
            throw error
        }

        // 4) Create the aggregate device that owns the tap.
        // Preferred device wins; otherwise we follow the system default.
        let outputUID = try resolveOutputUID()
        let clockUID = Self.stableClockUID(forOutputUID: outputUID)

        let description = Self.aggregateDescription(
            outputUID: outputUID,
            tapUUIDString: tapUUID.uuidString,
            clockUID: clockUID
        )
        var aggregateID: AudioObjectID = kAudioObjectUnknown
        let aggErr = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID)
        guard aggErr == noErr else {
            AudioHardwareDestroyProcessTap(tapID)
            throw SystemCaptureError.aggregateDeviceCreationFailed(aggErr)
        }
        log.info("created aggregate device id=\(aggregateID), clock=\(clockUID ?? "default", privacy: .public)")

        // 5) + 6) Hook the IOProc and start it.
        let procID: AudioDeviceIOProcID
        do {
            procID = try startIOProc(on: aggregateID)
        } catch {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            AudioHardwareDestroyProcessTap(tapID)
            throw error
        }

        stateQueue.sync {
            self.tapID = tapID
            self.tapUUIDString = tapUUID.uuidString
            self.aggregateID = aggregateID
            self.procID = procID
            self.isRunning = true
        }
        installPipeline(pipeline)
        log.info("system capture started, source format = \(pipeline.sourceFormat)")

        // Watch for default output device changes (user switches speakers
        // <-> headphones). The aggregate device pins to whatever output was
        // current at start time; we need to tear it down and rebuild it
        // around the new device, otherwise the tap goes silent.
        installDefaultOutputListener()
    }

    func stop() async {
        // Stop listening for output changes BEFORE we tear stuff down.
        removeDefaultOutputListener()

        let snapshot: (AudioObjectID, AudioObjectID, AudioDeviceIOProcID?) = stateQueue.sync {
            guard self.isRunning else { return (kAudioObjectUnknown, kAudioObjectUnknown, nil) }
            self.isRunning = false
            let t = self.tapID
            let a = self.aggregateID
            let p = self.procID
            self.tapID = kAudioObjectUnknown
            self.tapUUIDString = ""
            self.aggregateID = kAudioObjectUnknown
            self.procID = nil
            return (t, a, p)
        }
        let (tapID, aggregateID, procID) = snapshot

        if let procID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }

        // The last staged batch holds up to ~100 ms of audio the user
        // heard right before Stop — flush it so their final words still
        // reach the engine. `ioQueue.sync` waits out any in-flight
        // callback; after AudioDeviceStop no new ones arrive.
        if procID != nil, let pipe = currentPipeline() {
            ioQueue.sync {
                self.flushStagedAudio(pipeline: pipe)
            }
        }

        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }

        continuation?.finish()
        removePipeline()
        log.info("system capture stopped")
    }

    deinit {
        // Best effort — actor-less teardown. If the user forgot to stop,
        // CoreAudio releases the tap when the process exits anyway.
        if let procID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
    }

    // MARK: - Output device resolution

    /// User-pinned device if the UID still resolves to a real output device,
    /// otherwise the current system default. Falls back to system default on
    /// any failure to look up the pinned UID (e.g. headphones disconnected).
    private func resolveOutputUID() throws -> String {
        if let uid = preferredOutputUID, !uid.isEmpty,
           let _ = AudioDevices.deviceID(forUID: uid, direction: .output) {
            return uid
        }
        let deviceID = try Self.defaultSystemOutputDeviceID()
        return try Self.deviceUID(for: deviceID)
    }

    /// If the chosen output is a Bluetooth device, return the UID of the
    /// built-in speaker so the aggregate can use it as a stable clock master.
    /// For non-Bluetooth outputs we return nil — the aggregate will default
    /// to the sub-device's own clock, which is fine for wired devices.
    private static func stableClockUID(forOutputUID outputUID: String) -> String? {
        guard let outputDeviceID = AudioDevices.deviceID(forUID: outputUID, direction: .output) else {
            return nil
        }
        let transport = AudioDevices.transportType(for: outputDeviceID)
        guard AudioDevices.isBluetooth(transport) else { return nil }

        guard let builtInID = AudioDevices.builtInOutputDeviceID(),
              let uid = try? Self.deviceUID(for: builtInID)
        else { return nil }
        return uid
    }

    // MARK: - Default-output device watcher

    private static var defaultOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
        mScope:    kAudioObjectPropertyScopeGlobal,
        mElement:  kAudioObjectPropertyElementMain
    )

    private func installDefaultOutputListener() {
        var address = Self.defaultOutputAddress
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleDefaultOutputChange()
        }
        let err = AudioObjectAddPropertyListenerBlock(Self.systemObject, &address, listenerQueue, block)
        if err == noErr {
            self.defaultOutputListener = block
        } else {
            log.error("could not install default-output listener: \(err)")
        }
    }

    private func removeDefaultOutputListener() {
        guard let block = defaultOutputListener else { return }
        var address = Self.defaultOutputAddress
        AudioObjectRemovePropertyListenerBlock(Self.systemObject, &address, listenerQueue, block)
        self.defaultOutputListener = nil
    }

    /// Triggered when the user switches output (e.g. speakers ↔ headphones).
    /// We tear down the aggregate device and rebuild it around the new output.
    /// The tap itself is global and doesn't need recreation.
    private func handleDefaultOutputChange() {
        stateQueue.async { [weak self] in
            guard let self else { return }
            guard self.isRunning else { return }
            do {
                try self.rebuildAggregate()
            } catch {
                self.log.error("rebuild aggregate failed: \(error)")
            }
        }
    }

    /// Must run on stateQueue. Recreates the aggregate device and IO proc
    /// around the *current* default output device, keeping the tap.
    private func rebuildAggregate() throws {
        log.info("rebuilding aggregate for new default output")

        // 1) Tear down current aggregate + IO proc.
        if let p = procID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, p)
            AudioDeviceDestroyIOProcID(aggregateID, p)
            procID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = kAudioObjectUnknown
        }

        // 2) Flush whatever the OLD pipeline staged before the device
        // switch (up to ~100 ms) — through the OLD converter, since the
        // staged bytes are still in the old format.
        if let oldPipeline = currentPipeline() {
            ioQueue.sync {
                self.flushStagedAudio(pipeline: oldPipeline)
            }
        }

        // 3) Resolve the output device to bind the aggregate to.
        let outputUID = try resolveOutputUID()
        let clockUID = Self.stableClockUID(forOutputUID: outputUID)

        // 4) Re-read the tap format: it re-negotiates with the output
        // device (48 kHz speakers → 44.1 kHz headset, …), and feeding the
        // new audio through a converter built for the old rate produces
        // pitch-shifted garbage. Failures are surfaced on the event
        // stream — previously they only logged and the tap sat silently
        // dead while the HUD still said "running".
        let newPipeline: AudioPipeline
        do {
            newPipeline = try makePipeline(tapID: tapID)
        } catch {
            continuation?.yield(.error(.rebuildFailed(underlying: error)))
            throw error
        }

        // 5) Build a fresh aggregate referencing the same tap UUID.
        let description = Self.aggregateDescription(
            outputUID: outputUID,
            tapUUIDString: tapUUIDString,
            clockUID: clockUID
        )
        var newAggregateID: AudioObjectID = kAudioObjectUnknown
        let aggErr = AudioHardwareCreateAggregateDevice(description as CFDictionary, &newAggregateID)
        guard aggErr == noErr else {
            let error = SystemCaptureError.aggregateDeviceCreationFailed(aggErr)
            continuation?.yield(.error(.rebuildFailed(underlying: error)))
            throw error
        }

        do {
            // Install the pipeline before the IO proc starts so the first
            // new-format callback can never observe the stale one.
            let newProcID = try startIOProc(on: newAggregateID)
            installPipeline(newPipeline)
            aggregateID = newAggregateID
            procID = newProcID
            log.info("aggregate rebuilt around output \(outputUID, privacy: .public)")
        } catch {
            AudioHardwareDestroyAggregateDevice(newAggregateID)
            continuation?.yield(.error(.rebuildFailed(underlying: error)))
            throw error
        }
    }

    // MARK: - Pipeline / aggregate helpers

    /// Build the mono@tapRate → 16 kHz mono Float32 conversion pipeline
    /// for the tap's CURRENT format. Re-run on every aggregate rebuild —
    /// the tap re-negotiates its format with the output device.
    private func makePipeline(tapID: AudioObjectID) throws -> AudioPipeline {
        let asbd = try Self.readAudioTapStreamFormat(tapID: tapID)
        var sourceASBD = asbd
        guard let sourceFormat = AVAudioFormat(streamDescription: &sourceASBD) else {
            throw SystemCaptureError.formatUnavailable
        }
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw SystemCaptureError.formatUnavailable
        }
        // Whisper is allergic to cheap polyphase artifacts. Use the highest-
        // quality resampler the converter offers — costs more CPU but the
        // 48k→16k path produces clean audio instead of muddled phase smear.
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
        return AudioPipeline(sourceFormat: sourceFormat, converter: converter, targetFormat: targetFormat)
    }

    /// Aggregate-device description shared by `start()` (brand-new tap
    /// UUID) and `rebuildAggregate()` (existing tap UUID).
    private static func aggregateDescription(
        outputUID: String,
        tapUUIDString: String,
        clockUID: String?
    ) -> [String: Any] {
        var description: [String: Any] = [
            kAudioAggregateDeviceNameKey:           "MeetAndNote-Tap",
            kAudioAggregateDeviceUIDKey:            UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey:  outputUID,
            kAudioAggregateDeviceIsPrivateKey:      true,
            kAudioAggregateDeviceIsStackedKey:      false,
            kAudioAggregateDeviceTapAutoStartKey:   true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [
                    kAudioSubDeviceUIDKey: outputUID,
                    // Without drift compensation on the sub-device side,
                    // Bluetooth output (which has its own jitter / async
                    // clock) makes the aggregate go silent — the tap's
                    // produced samples pile up but never get pulled.
                    kAudioSubDeviceDriftCompensationKey: 1
                ]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey:               tapUUIDString
                ]
            ]
        ]
        // For Bluetooth outputs, force a stable on-device clock so the
        // aggregate doesn't try to use the BT codec clock as master.
        if let clockUID {
            description[kAudioAggregateDeviceClockDeviceKey] = clockUID
        }
        return description
    }

    /// Create the IO proc on `aggregateID` and start it. Shared by
    /// `start()` and `rebuildAggregate()` so both wire up identical
    /// plumbing.
    private func startIOProc(on aggregateID: AudioObjectID) throws -> AudioDeviceIOProcID {
        var procID: AudioDeviceIOProcID?
        let procErr = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, ioQueue) { [weak self] _, inInputData, _, _, _ in
            self?.handleAudioBuffer(inInputData)
        }
        guard procErr == noErr, let procID else {
            throw SystemCaptureError.ioProcCreationFailed(procErr)
        }
        let startErr = AudioDeviceStart(aggregateID, procID)
        guard startErr == noErr else {
            AudioDeviceDestroyIOProcID(aggregateID, procID)
            throw SystemCaptureError.startFailed(startErr)
        }
        return procID
    }

    // MARK: - Realtime IO

    /// Called on `ioQueue` for every audio chunk the tap delivers.
    private func handleAudioBuffer(_ inputData: UnsafePointer<AudioBufferList>) {
        guard let (pipe, isFirst) = pipelineForCallback() else { return }

        // Wrap the incoming AudioBufferList in an AVAudioPCMBuffer (no copy).
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: pipe.sourceFormat, bufferListNoCopy: inputData, deallocator: nil) else {
            return
        }
        let inputFrames = inBuffer.frameLength
        let asbd = pipe.sourceFormat.streamDescription.pointee

        if isFirst {
            log.info("""
                system tap first callback:
                  source format: \(pipe.sourceFormat)
                  isInterleaved: \(pipe.sourceFormat.isInterleaved)
                  channelCount: \(pipe.sourceFormat.channelCount)
                  sampleRate: \(pipe.sourceFormat.sampleRate)
                  ASBD.mFormatID: \(asbd.mFormatID)
                  ASBD.mFormatFlags: \(asbd.mFormatFlags)
                  ASBD.mBytesPerFrame: \(asbd.mBytesPerFrame)
                  ASBD.mBytesPerPacket: \(asbd.mBytesPerPacket)
                  ASBD.mFramesPerPacket: \(asbd.mFramesPerPacket)
                  ASBD.mBitsPerChannel: \(asbd.mBitsPerChannel)
                  inBuffer.frameLength: \(inputFrames)
                """)
            // Dump first 8 sample values
            if let chData = inBuffer.floatChannelData?[0] {
                let preview = (0..<min(8, Int(inputFrames))).map { String(format: "%.4f", chData[$0]) }.joined(separator: ", ")
                log.info("first samples: [\(preview)]")
            }
        }

        guard inputFrames > 0 else { return }

        // The tap is asked for mono, so every frame is one contiguous run
        // of bytes in buffer 0 — stage them and convert + emit once ~100
        // ms has accumulated. A non-mono tap format (not expected) falls
        // back to immediate conversion so audio never stalls behind a
        // batching path that assumed the wrong layout.
        if pipe.sourceFormat.channelCount == 1 {
            let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
            if let raw = inList.first, let mData = raw.mData {
                stagedBytes.append(Data(bytes: mData, count: Int(raw.mDataByteSize)))
                stagedFrames += inputFrames
                let chunkFrames = AVAudioFrameCount(Double(pipe.sourceFormat.sampleRate) * Self.emitChunkSeconds)
                if stagedFrames >= chunkFrames {
                    flushStagedAudio(pipeline: pipe)
                }
                return
            }
        }

        convertAndEmit(buffer: inBuffer, pipeline: pipe)
    }

    /// Convert the staged raw tap bytes and emit them as one chunk. Runs
    /// on `ioQueue` — from the IO callback when the batch fills, and via
    /// `ioQueue.sync` from `stop()` / `rebuildAggregate()` so the final
    /// partial batch isn't dropped.
    private func flushStagedAudio(pipeline pipe: AudioPipeline) {
        guard stagedFrames > 0, !stagedBytes.isEmpty else { return }

        let frames = stagedFrames
        guard let pcm = AVAudioPCMBuffer(pcmFormat: pipe.sourceFormat, frameCapacity: frames) else {
            stagedBytes.removeAll(keepingCapacity: true)
            stagedFrames = 0
            return
        }
        pcm.frameLength = frames
        let outList = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
        if let dst = outList.first?.mData {
            let dstCapacity = Int(outList.first?.mDataByteSize ?? 0)
            stagedBytes.withUnsafeBytes { raw in
                if let base = raw.baseAddress, raw.count > 0 {
                    memcpy(dst, base, min(raw.count, dstCapacity))
                }
            }
        }
        stagedBytes.removeAll(keepingCapacity: true)
        stagedFrames = 0
        convertAndEmit(buffer: pcm, pipeline: pipe)
    }

    /// One-shot conversion of `buffer` to 16 kHz mono Float32 + emission.
    private func convertAndEmit(buffer: AVAudioPCMBuffer, pipeline pipe: AudioPipeline) {
        let ratio = pipe.targetFormat.sampleRate / pipe.sourceFormat.sampleRate
        let outCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 1024)
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: pipe.targetFormat, frameCapacity: outCapacity) else { return }

        var supplied = false
        var convError: NSError?
        let status = pipe.converter.convert(to: outBuffer, error: &convError) { _, outStatus in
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
                log.error("conversion error: \(convError.localizedDescription)")
            }
            return
        }

        let outFrames = Int(outBuffer.frameLength)
        guard outFrames > 0, let floatChannel = outBuffer.floatChannelData?[0] else { return }

        let samples = Array(UnsafeBufferPointer(start: floatChannel, count: outFrames))
        let rms = computeRMS(samples)
        continuation?.yield(.samples(samples, rms: rms))
    }

    private func computeRMS(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for s in samples { sum += s * s }
        return (sum / Float(samples.count)).squareRoot()
    }

    // MARK: - CoreAudio property helpers

    private static let systemObject = AudioObjectID(kAudioObjectSystemObject)

    private static func translatePIDToAudioObject(pid: pid_t) throws -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )
        var inPID = pid
        var dataSize = UInt32(MemoryLayout<AudioObjectID>.size)
        var result: AudioObjectID = kAudioObjectUnknown
        let qualifierSize = UInt32(MemoryLayout<pid_t>.size)
        let err = withUnsafePointer(to: &inPID) { qualifierPtr in
            AudioObjectGetPropertyData(systemObject, &address, qualifierSize, qualifierPtr, &dataSize, &result)
        }
        guard err == noErr else { throw SystemCaptureError.ourProcessIDUnavailable(err) }
        return result
    }

    private static func defaultSystemOutputDeviceID() throws -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var deviceID: AudioDeviceID = kAudioObjectUnknown
        let err = AudioObjectGetPropertyData(systemObject, &address, 0, nil, &dataSize, &deviceID)
        guard err == noErr else { throw SystemCaptureError.defaultOutputUnavailable(err) }
        return deviceID
    }

    private static func deviceUID(for deviceID: AudioDeviceID) throws -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )
        var dataSize = UInt32(MemoryLayout<CFString?>.size)
        var uid: CFString? = nil
        let err = withUnsafeMutablePointer(to: &uid) { ptr in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, ptr)
        }
        guard err == noErr, let result = uid as String? else {
            throw SystemCaptureError.defaultOutputUnavailable(err)
        }
        return result
    }

    private static func readAudioTapStreamFormat(tapID: AudioObjectID) throws -> AudioStreamBasicDescription {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope:    kAudioObjectPropertyScopeGlobal,
            mElement:  kAudioObjectPropertyElementMain
        )
        var dataSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var asbd = AudioStreamBasicDescription()
        let err = AudioObjectGetPropertyData(tapID, &address, 0, nil, &dataSize, &asbd)
        guard err == noErr else { throw SystemCaptureError.streamDescriptionUnavailable(err) }
        return asbd
    }
}
