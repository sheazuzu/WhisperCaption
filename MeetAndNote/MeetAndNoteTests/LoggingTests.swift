import Foundation
import Testing
@testable import MeetAndNote

@Suite("Private rotating diagnostics")
struct LoggingTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("diagnostic-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("Records preserve task IDs but discard raw errors and unknown model strings")
    func safeRecords() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DiagnosticLogStore(directory: root.appendingPathComponent("logs"))
        let id = UUID()
        store.record(.minutesFailed, level: .error, taskID: id,
            selection: .init(provider: .deepseek, modelID: "sk-secret\nclient-name"),
            error: MinutesError.network("Authorization: sk-secret; confidential meeting"))
        store.record(.validationFailed, level: .error, taskID: id, error: MinutesError.invalidCitation(block: 6))
        let exported = root.appendingPathComponent("export.jsonl")
        try await store.export(to: exported)
        let text = try String(contentsOf: exported, encoding: .utf8)
        #expect(text.contains(id.uuidString))
        #expect(text.contains("invalid_citation"))
        #expect(text.contains("\"block\":6"))
        #expect(!text.contains("sk-secret"))
        #expect(!text.contains("client-name"))
        #expect(!text.contains("confidential"))
        for line in text.split(separator: "\n") {
            _ = try JSONSerialization.jsonObject(with: Data(line.utf8))
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: exported.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test("Rotation keeps current plus four archives under the configured size")
    func rotation() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DiagnosticLogStore(directory: root, maxBytes: 700)
        for i in 0..<35 {
            store.record(.requestCompleted, metrics: [.attempt: i])
            try await store.flush()
        }
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        #expect(files.count == 5)
        for file in files {
            #expect(try Data(contentsOf: file).count <= 700)
        }
    }

    @Test("Retention cleans expired files; clear preserves unrelated files and permits future writes")
    func retentionAndClear() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("diagnostic-3.jsonl")
        try Data("old".utf8).write(to: old)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-8 * 86_400)], ofItemAtPath: old.path)
        let unrelated = root.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: unrelated)
        let store = DiagnosticLogStore(directory: root)
        _ = try await store.prepareDirectory()
        #expect(!FileManager.default.fileExists(atPath: old.path))
        store.record(.appStarted)
        try await store.clear()
        #expect(try String(contentsOf: unrelated, encoding: .utf8) == "keep")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("diagnostic-0.jsonl").path))
        store.record(.appStopped)
        try await store.flush()
        #expect(try String(contentsOf: root.appendingPathComponent("diagnostic-0.jsonl"), encoding: .utf8).contains("appStopped"))
    }

    @Test("Debug is opt in, expires, and never changes privacy filtering")
    func temporaryDebug() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestLogClock()
        let store = DiagnosticLogStore(directory: root, clock: { clock.now })
        store.record(.requestStarted, level: .debug)
        try await store.flush()
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("diagnostic-0.jsonl").path))
        #expect(await store.setDebugEnabled(true) != nil)
        store.record(.requestStarted, level: .debug, error: MinutesError.network("secret"))
        try await store.flush()
        clock.advance(901)
        #expect(await store.debugExpiration() == nil)
        store.record(.requestStarted, level: .debug)
        try await store.flush()
        let text = try String(contentsOf: root.appendingPathComponent("diagnostic-0.jsonl"), encoding: .utf8)
        #expect(text.split(separator: "\n").count == 1)
        #expect(!text.contains("secret"))
    }

    @Test("Concurrent records and export produce complete JSON lines")
    func concurrency() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DiagnosticLogStore(directory: root.appendingPathComponent("logs"))
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<100 { group.addTask { store.record(.requestCompleted, metrics: [.attempt: i]) } }
        }
        let output = root.appendingPathComponent("out.jsonl")
        try await store.export(to: output)
        let lines = try String(contentsOf: output, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 100)
        for line in lines { _ = try JSONSerialization.jsonObject(with: Data(line.utf8)) }
    }

    @Test("Task-local correlation survives child tasks and shutdown drains pending records")
    func correlationAndShutdown() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DiagnosticLogStore(directory: root)
        let id = UUID()
        await DiagnosticContext.$taskID.withValue(id) {
            await Task { store.record(.requestCompleted) }.value
        }
        store.shutdown()
        let text = try String(contentsOf: root.appendingPathComponent("diagnostic-0.jsonl"), encoding: .utf8)
        #expect(text.contains(id.uuidString))
    }

    @Test("File failures do not throw from record or overwrite an occupied path")
    func unavailableDirectory() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let occupied = root.appendingPathComponent("occupied")
        try Data("keep".utf8).write(to: occupied)
        let store = DiagnosticLogStore(directory: occupied)
        store.record(.appStarted)
        await #expect(throws: (any Error).self) { try await store.flush() }
        #expect(try String(contentsOf: occupied, encoding: .utf8) == "keep")
    }

    @Test("Symlink logs cannot overwrite or delete outside data")
    func symlinkSafety() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let logs = root.appendingPathComponent("logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let target = root.appendingPathComponent("private.txt")
        try Data("untouched".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: logs.appendingPathComponent("diagnostic-0.jsonl"), withDestinationURL: target)
        let store = DiagnosticLogStore(directory: logs)
        store.record(.appStarted)
        await #expect(throws: (any Error).self) { try await store.flush() }
        await #expect(throws: (any Error).self) { try await store.clear() }
        #expect(try String(contentsOf: target, encoding: .utf8) == "untouched")
    }
}

private nonisolated final class TestLogClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date()
    var now: Date { lock.withLock { value } }
    func advance(_ interval: TimeInterval) { lock.withLock { value = value.addingTimeInterval(interval) } }
}
