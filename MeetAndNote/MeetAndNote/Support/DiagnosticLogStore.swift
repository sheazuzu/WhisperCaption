import Foundation
import OSLog

nonisolated enum DiagnosticEvent: String, Codable, Sendable {
    case appStarted, appStopped, captureStarted, captureStopped, captureFailed
    case minutesStarted, minutesCompleted, minutesFailed, minutesCancelled, minutesSaved, minutesSaveFailed
    case chunksPrepared, chunkStarted, mergeStarted, validationFailed
    case requestStarted, requestCompleted, requestFailed, requestRetry
    case debugEnabled, debugDisabled
}

nonisolated enum DiagnosticLevel: String, Codable, Sendable { case debug, info, warning, error }
nonisolated enum DiagnosticMetric: String, Sendable {
    case elapsedMS, httpStatus, attempt, inputBytes, chunks, chunk, round, block, responseBytes
    case osMajor, osMinor, osPatch
}

nonisolated struct DiagnosticRecord: Codable, Sendable {
    let timestamp: Date
    let level: DiagnosticLevel
    let event: DiagnosticEvent
    let taskID: UUID?
    let provider: String?
    let model: String?
    let reason: String?
    let metrics: [String: Int]
    let appVersion: String?
    let appBuild: String?
}

nonisolated enum DiagnosticContext {
    @TaskLocal static var taskID: UUID?
}

nonisolated final class DiagnosticLogStore: @unchecked Sendable {
    static let shared: DiagnosticLogStore = {
        let fm = FileManager.default
        let library = fm.urls(for: .libraryDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let args = ProcessInfo.processInfo.arguments
        let testing = args.contains("-WCFixtureUIMode") || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let root = testing ? fm.temporaryDirectory.appendingPathComponent("MeetAndNote-Diagnostics-\(ProcessInfo.processInfo.processIdentifier)")
            : library.appendingPathComponent("Logs/MeetAndNote")
        return DiagnosticLogStore(directory: root)
    }()

    let directory: URL
    private let queue = DispatchQueue(label: "com.sheazuzu.MeetAndNote.diagnostics", qos: .utility)
    private let slots = DispatchSemaphore(value: 512)
    private let maxBytes: Int
    private let maxFiles: Int
    private let retention: TimeInterval
    private let clock: @Sendable () -> Date
    private var buffer = Data()
    private var scheduled = false
    private var debugUntil: Date?
    private var fileFailureReported = false
    private var maintenance: DispatchSourceTimer?
    private let logger = Logger(subsystem: "com.sheazuzu.MeetAndNote", category: "Diagnostics")

    init(directory: URL, maxBytes: Int = 5 * 1_024 * 1_024, maxFiles: Int = 5,
         retention: TimeInterval = 7 * 86_400, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.maxBytes = max(512, maxBytes)
        self.maxFiles = min(max(1, maxFiles), 5)
        self.retention = retention
        self.clock = clock
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 3_600, leeway: .seconds(60))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            do { try self.prepare(); try self.prune() }
            catch { self.logger.error("Diagnostic retention maintenance unavailable.") }
        }
        maintenance = timer
        timer.resume()
    }

    deinit { maintenance?.cancel() }

    private static func version(_ key: String) -> String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              value.count <= 32, value.unicodeScalars.allSatisfy({ (48...57).contains($0.value) || $0 == "." }) else { return nil }
        return value
    }

    func record(_ event: DiagnosticEvent, level: DiagnosticLevel = .info, taskID: UUID? = DiagnosticContext.taskID,
                selection: MinutesSelection? = nil, error: (any Error)? = nil,
                metrics: [DiagnosticMetric: Int] = [:]) {
        var values = Dictionary(uniqueKeysWithValues: metrics.map { ($0.key.rawValue, $0.value) })
        let reason = Self.reason(error, metrics: &values)
        let record = DiagnosticRecord(timestamp: clock(), level: level, event: event, taskID: taskID,
            provider: selection?.provider.rawValue, model: selection?.model?.id, reason: reason, metrics: values,
            appVersion: Self.version("CFBundleShortVersionString"), appBuild: Self.version("CFBundleVersion"))
        guard slots.wait(timeout: .now()) == .success else { return }
        queue.async { [self] in
            defer { slots.signal() }
            if level == .debug, !(debugUntil.map { clock() < $0 } ?? false) { return }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            guard var data = try? encoder.encode(record), data.count < min(8_192, maxBytes) else { return }
            let line = String(decoding: data, as: UTF8.self)
            switch level {
            case .debug: logger.debug("\(line, privacy: .public)")
            case .info: logger.info("\(line, privacy: .public)")
            case .warning: logger.warning("\(line, privacy: .public)")
            case .error: logger.error("\(line, privacy: .public)")
            }
            data.append(10)
            if buffer.count + data.count > min(64 * 1_024, maxBytes) { drainSafely() }
            buffer.append(data)
            if !scheduled {
                scheduled = true
                queue.asyncAfter(deadline: .now() + 0.5) { [self] in scheduled = false; drainSafely() }
            }
        }
    }

    static func reason(_ error: (any Error)?, metrics: inout [String: Int]) -> String? {
        guard let error else { return nil }
        if error is CancellationError { return "cancelled" }
        guard let value = error as? MinutesError else { return "unclassified" }
        switch value {
        case .invalidInput: return "invalid_input"
        case .invalidResponse: return "invalid_response"
        case .missingConfiguration: return "credentials_unavailable"
        case .unsafePath: return "unsafe_path"
        case .missingSession: return "session_changed"
        case .unsupportedVersion: return "unsupported_version"
        case .storageFailure: return "storage_failure"
        case .cancelled: return "cancelled"
        case .network: return "network_failure"
        case .budgetExceeded: return "budget_exceeded"
        case .incompleteResponse: return "incomplete_response"
        case .invalidDocument: return "invalid_document"
        case .documentStructure(let block, let field):
            metrics["block"] = block
            return "invalid_document_" + field.rawValue
        case .unsupportedOutput: return "unsupported_output"
        case .invalidCitation(let block): metrics["block"] = block; return "invalid_citation"
        case .unknownCitation(let block, let count):
            metrics["block"] = block
            metrics["unknownReferences"] = count
            return "unknown_citation"
        case .missingFinalEvidence(let block): metrics["block"] = block; return "missing_final_evidence"
        }
    }

    func setDebugEnabled(_ enabled: Bool) async -> Date? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                debugUntil = enabled ? clock().addingTimeInterval(15 * 60) : nil
                continuation.resume(returning: debugUntil)
            }
        }
    }

    func debugExpiration() async -> Date? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: debugUntil.flatMap { clock() < $0 ? $0 : nil })
            }
        }
    }

    func prepareDirectory() async throws -> URL {
        try await perform { try self.prepare(); try self.prune(); return self.directory }
    }

    func clear() async throws {
        try await perform {
            self.buffer.removeAll(keepingCapacity: false)
            try self.prepare()
            for index in 0..<self.maxFiles {
                let url = self.file(index)
                if try self.existsSafely(url) { try FileManager.default.removeItem(at: url) }
            }
        }
    }

    func export(to destination: URL) async throws {
        try await perform {
            try self.drain()
            try self.prepare()
            try self.prune()
            let root = self.directory.standardizedFileURL.path + "/"
            guard !destination.standardizedFileURL.path.hasPrefix(root) else { throw CocoaError(.fileWriteNoPermission) }
            try self.validatePath(destination)
            var snapshot = Data()
            for index in (0..<self.maxFiles).reversed() {
                let url = self.file(index)
                if try self.existsSafely(url) {
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    let data = try handle.read(upToCount: self.maxBytes + 1) ?? Data()
                    guard data.count <= self.maxBytes else { throw CocoaError(.fileReadTooLarge) }
                    snapshot.append(data)
                }
            }
            try snapshot.write(to: destination, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        }
    }

    func flush() async throws { try await perform { try self.drain() } }

    func shutdown() {
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in drainSafely(); done.signal() }
        _ = done.wait(timeout: .now() + 1)
    }

    private func perform<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }

    private func file(_ index: Int) -> URL { directory.appendingPathComponent("diagnostic-\(index).jsonl") }

    private func validatePath(_ url: URL) throws {
        guard url.isFileURL else { throw CocoaError(.fileReadNoPermission) }
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        for part in url.standardizedFileURL.pathComponents.dropFirst() {
            current.appendPathComponent(part)
            let attributes: [FileAttributeKey: Any]
            do { attributes = try FileManager.default.attributesOfItem(atPath: current.path) }
            catch let error as NSError where error.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) { continue }
            if attributes[.type] as? FileAttributeType == .typeSymbolicLink {
                let aliases = ["/var": "private/var", "/tmp": "private/tmp"]
                let target = try FileManager.default.destinationOfSymbolicLink(atPath: current.path)
                guard let expected = aliases[current.path], target == expected || target == "/" + expected else { throw CocoaError(.fileReadNoPermission) }
            }
        }
    }

    private func existsSafely(_ url: URL) throws -> Bool {
        try validatePath(url)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw CocoaError(.fileReadNoPermission) }
        return true
    }

    private func prepare() throws {
        try validatePath(directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    private func prune() throws {
        for index in 0..<maxFiles {
            let url = file(index)
            if try existsSafely(url) {
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                let modified = attributes[.modificationDate] as? Date ?? .distantPast
                let created = attributes[.creationDate] as? Date ?? modified
                let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
                if clock().timeIntervalSince(min(created, modified)) >= retention || size > maxBytes {
                    try FileManager.default.removeItem(at: url)
                } else {
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                }
            }
        }
    }

    private func rotate() throws {
        if try existsSafely(file(maxFiles - 1)) { try FileManager.default.removeItem(at: file(maxFiles - 1)) }
        if maxFiles > 1 {
            for index in stride(from: maxFiles - 2, through: 0, by: -1) {
                if try existsSafely(file(index)) { try FileManager.default.moveItem(at: file(index), to: file(index + 1)) }
            }
        }
    }

    private func drain() throws {
        guard !buffer.isEmpty else { return }
        let data = buffer
        buffer.removeAll(keepingCapacity: true)
        try prepare()
        try prune()
        if try existsSafely(file(0)) {
            let attributes = try FileManager.default.attributesOfItem(atPath: file(0).path)
            let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
            let created = attributes[.creationDate] as? Date ?? .distantPast
            if size + data.count > maxBytes || clock().timeIntervalSince(created) >= 86_400 { try rotate() }
        }
        if !(try existsSafely(file(0))) {
            guard FileManager.default.createFile(atPath: file(0).path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        }
        let handle = try FileHandle(forWritingTo: file(0))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    private func drainSafely() {
        do { try drain() }
        catch {
            if !fileFailureReported { logger.error("File diagnostics unavailable; application continues with OSLog."); fileFailureReported = true }
        }
    }
}
