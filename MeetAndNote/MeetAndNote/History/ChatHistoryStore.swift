import Foundation
import OSLog

nonisolated struct MinutesSessionToken: Equatable, Sendable {
    let id: String
    let createdAt: Date
    let generation: UInt64
    fileprivate let storeID: UUID

    var sessionID: String { id }
}

/// Persists chat sessions on disk and exposes an @Observable index so
/// Settings and the main-window picker react when sessions are created,
/// updated or deleted.
///
/// Layout (under `~/Library/Application Support/MeetAndNote/Chats/`):
///   2026-05-12-14-30-22/
///     session.json
///     images/
///       <uuid>.png
///       <uuid>.png
///
/// Why split text from PNGs: a single session can include 30+ screenshots
/// at ~1–5 MB each; base64-inlining them inside the JSON pushes file sizes
/// well past 100 MB and breaks the "user can read this with TextEdit" goal.
@MainActor
@Observable
final class ChatHistoryStore {

    /// Lightweight row shown by the Settings list and the TopBar picker.
    /// Doesn't carry caption bodies — those are loaded on demand by
    /// `load(id:)` when the user actually opens the chat.
    struct SessionMeta: Identifiable, Hashable, Sendable {
        let id: String
        let createdAt: Date
        let updatedAt: Date
        let captionCount: Int
        let screenshotCount: Int
        let onDiskBytes: Int64
        /// User-provided chat name. `nil`/empty ⇒ fall back to `id`.
        let title: String?

        var displayName: String {
            if let t = title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                return t
            }
            return id
        }

        var hasCustomTitle: Bool {
            guard let t = title?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
            return !t.isEmpty
        }
    }

    /// Sorted newest-first. SwiftUI observes this — mutate only on
    /// MainActor via `refreshIndex()`.
    private(set) var index: [SessionMeta] = []

    /// Root folder containing every `<id>/` session sub-folder.
    let directory: URL

    private let log = Log.ChatHistoryStore
    private var sessionGenerations: [String: UInt64] = [:]
    private let generationStoreID = UUID()

    typealias SessionGenerationToken = MinutesSessionToken

    private static let sideFileNames: Set<String> = ["minutes-input.json", "minutes.json"]

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        directory = appSupport.appendingPathComponent("MeetAndNote/Chats", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        refreshIndex()
    }

    /// Test- and fixture-friendly initialiser. Points the store at an
    /// arbitrary directory instead of Application Support, so test
    /// scaffolding can build a clean history root per run and UI tests
    /// can seed a temp folder with prebuilt sessions + screenshots.
    /// Production code does not call this — the `init()` overload resolves
    /// the canonical Application Support path.
    init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        refreshIndex()
    }

    // MARK: - URLs

    /// Folder URL for the given session id.
    func sessionFolderURL(for id: String) -> URL {
        directory.appendingPathComponent(id, isDirectory: true)
    }

    private func sessionJSONURL(for id: String) -> URL {
        sessionFolderURL(for: id).appendingPathComponent("session.json")
    }

    /// `images/` sub-folder for the given session.
    func imagesFolderURL(for id: String) -> URL {
        sessionFolderURL(for: id).appendingPathComponent("images", isDirectory: true)
    }

    /// Convenience: image store scoped to the session.
    func imageStore(forSessionID id: String) -> ChatImageStore {
        let folder = imagesFolderURL(for: id)
        return ChatImageStore(imagesFolder: folder)
    }

    // MARK: - Index

    /// Rebuilds `index` from disk — reads and decodes EVERY session.json
    /// under the history root, so it's O(all sessions). Reserved for
    /// construction and explicit rescan points (delete, test fixtures);
    /// the per-save path is the incremental `updateIndexEntry`.
    func refreshIndex() {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        var metas: [SessionMeta] = []
        let decoder = Self.makeDecoder()

        for folder in items {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            let jsonURL = folder.appendingPathComponent("session.json")
            guard let data = try? Data(contentsOf: jsonURL),
                  let session = try? decoder.decode(ChatSession.self, from: data) else {
                continue
            }
            let jsonSize = (try? jsonURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { Int64($0) } ?? 0
            let imgFolder = folder.appendingPathComponent("images")
            let imgSize = Self.folderByteSize(at: imgFolder)
            let pngCount = (try? FileManager.default.contentsOfDirectory(atPath: imgFolder.path))?
                .filter { $0.hasSuffix(".png") }
                .count ?? 0

            metas.append(SessionMeta(
                id: session.id,
                createdAt: session.createdAt,
                updatedAt: session.updatedAt,
                captionCount: session.captions.count,
                screenshotCount: pngCount,
                onDiskBytes: jsonSize + imgSize + Self.sideFileByteSize(at: folder),
                title: session.title
            ))
        }
        index = metas.sorted { $0.createdAt > $1.createdAt }
    }

    // MARK: - CRUD

    /// Loads a full session. PNG bytes are NOT loaded eagerly — UI code
    /// reads them on demand through `ChatImageStore`.
    func load(id: String) -> ChatSession? {
        let url = sessionJSONURL(for: id)
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let session = try? Self.makeDecoder().decode(ChatSession.self, from: data) else {
            log.error("failed to decode chat session at \(url.path, privacy: .public)")
            return nil
        }
        return session
    }

    /// Atomically writes `session.json`. PNG payloads are written by
    /// `ChatImageStore` at the moment the caption is created — this method
    /// doesn't touch the images folder.
    ///
    /// Index maintenance is incremental (`updateIndexEntry`): autosave
    /// fires every few seconds during transcription, and the previous
    /// full `refreshIndex()` re-read + re-decoded EVERY session.json in
    /// the history on each write — a cost that scaled linearly with
    /// history size and blocked the main thread (which the audio pumps
    /// used to depend on). Only this session's row is touched now.
    func save(_ session: ChatSession) {
        let folder = sessionFolderURL(for: session.id)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = sessionJSONURL(for: session.id)
        do {
            let data = try Self.makeEncoder().encode(session)
            try data.write(to: url, options: .atomic)
            updateIndexEntry(for: session, jsonBytes: Int64(data.count))
        } catch {
            log.error("failed to write chat session \(session.id, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    /// Refresh (or insert) the index row for one session without touching
    /// any other session's folder. `jsonBytes` is the size of the
    /// `session.json` we just wrote — reading it back from disk would
    /// race with the atomic replace anyway.
    private func updateIndexEntry(for session: ChatSession, jsonBytes: Int64) {
        let folder = sessionFolderURL(for: session.id)
        let imgFolder = imagesFolderURL(for: session.id)
        let pngCount = (try? FileManager.default.contentsOfDirectory(atPath: imgFolder.path))?
            .filter { $0.hasSuffix(".png") }
            .count ?? 0
        let meta = SessionMeta(
            id: session.id,
            createdAt: session.createdAt,
            updatedAt: session.updatedAt,
            captionCount: session.captions.count,
            screenshotCount: pngCount,
            onDiskBytes: jsonBytes + Self.folderByteSize(at: imgFolder) + Self.sideFileByteSize(at: folder),
            title: session.title
        )
        if let position = index.firstIndex(where: { $0.id == session.id }) {
            index[position] = meta
        } else {
            // Index is newest-first by createdAt; insert ahead of the
            // first strictly older session (createdAt never changes for
            // a given id, so position is stable).
            let insertAt = index.firstIndex(where: { $0.createdAt < session.createdAt }) ?? index.count
            index.insert(meta, at: insertAt)
        }
    }

    /// Removes the entire session folder (JSON + images/). Idempotent:
    /// calling on an unknown id is a no-op.
    func delete(id: String) {
        guard Self.isSafeSessionID(id) else { return }
        sessionGenerations[id] = (sessionGenerations[id] ?? 0) &+ 1
        let folder = sessionFolderURL(for: id)
        guard (try? Self.validateStoragePath(folder)) != nil else { return }
        try? FileManager.default.removeItem(at: folder)
        refreshIndex()
    }

    /// Updates the user-editable `title` on the session with the given
    /// id, re-writes `session.json` and refreshes the index so the UI
    /// picks up the new name immediately. The on-disk folder (= the id)
    /// is intentionally left untouched so screenshot references and the
    /// user's bookmarks keep working.
    ///
    /// Passing `nil` or a whitespace-only string clears the custom name
    /// and reverts the display to the timestamp id.
    @discardableResult
    func rename(id: String, to newTitle: String?) -> Bool {
        guard var session = load(id: id) else { return false }
        let trimmed = newTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        session.title = (trimmed?.isEmpty == false) ? trimmed : nil
        save(session)
        return true
    }

    // MARK: - IDs

    /// Picks an unused id derived from `date`. The base form is
    /// `yyyy-MM-dd-HH-mm-ss`; if a folder with that name already exists
    /// (rapid double-press of "New chat") `-1`, `-2`, … are appended
    /// until we find a free slot.
    func newSessionID(at date: Date = Date()) -> String {
        let base = ChatSession.idFormatter.string(from: date)
        var candidate = base
        var suffix = 1
        while FileManager.default.fileExists(atPath: sessionFolderURL(for: candidate).path) {
            candidate = "\(base)-\(suffix)"
            suffix += 1
        }
        return candidate
    }

    /// True if a session with that id exists on disk.
    func exists(id: String) -> Bool {
        FileManager.default.fileExists(atPath: sessionJSONURL(for: id).path)
    }

    // MARK: - Minutes side files

    func minutesSessionToken(id: String) throws -> MinutesSessionToken {
        let identity = try readSessionIdentity(sessionID: id)
        return try generationToken(sessionID: id, createdAt: identity.createdAt)
    }

    func generationToken(sessionID: String, createdAt: Date) throws -> SessionGenerationToken {
        try validateSessionIdentity(sessionID: sessionID, createdAt: createdAt)
        let generation = sessionGenerations[sessionID] ?? 0
        sessionGenerations[sessionID] = generation
        return MinutesSessionToken(
            id: sessionID,
            createdAt: Date(timeIntervalSince1970: floor(createdAt.timeIntervalSince1970)),
            generation: generation,
            storeID: generationStoreID
        )
    }

    func validateGenerationToken(_ token: MinutesSessionToken) throws {
        guard token.storeID == generationStoreID,
              sessionGenerations[token.sessionID] == token.generation else {
            throw MinutesError.missingSession
        }
        try validateSessionIdentity(sessionID: token.sessionID, createdAt: token.createdAt)
    }

    func sideFileURL(named name: String, token: SessionGenerationToken) throws -> URL {
        guard Self.sideFileNames.contains(name) else { throw MinutesError.unsafePath }
        try validateGenerationToken(token)
        let url = sessionFolderURL(for: token.sessionID).appendingPathComponent(name)
        try Self.validateStoragePath(url)
        return url
    }

    func commitSideFile(_ data: Data, named name: String, token: SessionGenerationToken) throws {
        guard data.count <= 2 * 1_024 * 1_024 else { throw MinutesError.budgetExceeded }
        let url = try sideFileURL(named: name, token: token)
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw MinutesError.storageFailure
        }
        updateSideFileStatistics(sessionID: token.sessionID)
    }

    func removeSideFile(named name: String, token: SessionGenerationToken) throws {
        let url = try sideFileURL(named: name, token: token)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw MinutesError.storageFailure
        }
        updateSideFileStatistics(sessionID: token.sessionID)
    }

    nonisolated static func isSafeSessionID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 200 && id != "." && id != ".."
            && id.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
            }
    }

    static func validateStoragePath(_ url: URL) throws {
        guard url.isFileURL else { throw MinutesError.unsafePath }
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        for component in url.standardizedFileURL.pathComponents.dropFirst() {
            current.appendPathComponent(component)
            let attributes: [FileAttributeKey: Any]
            do {
                attributes = try FileManager.default.attributesOfItem(atPath: current.path)
            } catch {
                let code = (error as NSError).code
                if (error as NSError).domain == NSCocoaErrorDomain,
                   code == NSFileNoSuchFileError || code == NSFileReadNoSuchFileError {
                    continue
                }
                throw MinutesError.storageFailure
            }
            if attributes[.type] as? FileAttributeType == .typeSymbolicLink {
                let systemAliases = ["/var": "/private/var", "/tmp": "/private/tmp"]
                guard let expected = systemAliases[current.path],
                      let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: current.path),
                      destination == expected || "/" + destination == expected else {
                    throw MinutesError.unsafePath
                }
            }
        }
    }

    private func validateSessionIdentity(sessionID: String, createdAt: Date) throws {
        guard createdAt.timeIntervalSince1970.isFinite else { throw MinutesError.invalidInput("会话时间无效。") }
        let session = try readSessionIdentity(sessionID: sessionID)
        guard floor(session.createdAt.timeIntervalSince1970) == floor(createdAt.timeIntervalSince1970) else {
            throw MinutesError.missingSession
        }
    }

    private func readSessionIdentity(sessionID: String) throws -> SessionIdentity {
        guard Self.isSafeSessionID(sessionID) else { throw MinutesError.unsafePath }
        let url = sessionJSONURL(for: sessionID)
        try Self.validateStoragePath(url)
        guard FileManager.default.fileExists(atPath: url.path) else { throw MinutesError.missingSession }
        let size = Self.regularFileByteSize(at: url)
        guard size > 0, size <= 64 * 1_024 * 1_024 else { throw MinutesError.storageFailure }
        guard let data = try? Data(contentsOf: url),
              let session = try? Self.makeDecoder().decode(SessionIdentity.self, from: data),
              session.id == sessionID else {
            throw MinutesError.missingSession
        }
        return session
    }

    private nonisolated struct SessionIdentity: Decodable, Sendable {
        let id: String
        let createdAt: Date
    }

    private func updateSideFileStatistics(sessionID: String) {
        guard let position = index.firstIndex(where: { $0.id == sessionID }) else { return }
        let old = index[position]
        let folder = sessionFolderURL(for: sessionID)
        let size = Self.regularFileByteSize(at: sessionJSONURL(for: sessionID))
            + Self.folderByteSize(at: imagesFolderURL(for: sessionID))
            + Self.sideFileByteSize(at: folder)
        index[position] = SessionMeta(
            id: old.id, createdAt: old.createdAt, updatedAt: old.updatedAt,
            captionCount: old.captionCount, screenshotCount: old.screenshotCount,
            onDiskBytes: size, title: old.title
        )
    }

    private static func sideFileByteSize(at folder: URL) -> Int64 {
        sideFileNames.reduce(0) { $0 + regularFileByteSize(at: folder.appendingPathComponent($1)) }
    }

    private static func regularFileByteSize(at url: URL) -> Int64 {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular else { return 0 }
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }

    // MARK: - Internals

    private static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    private static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    /// Sum of all file sizes inside `folder`. Returns 0 if the folder
    /// doesn't exist. Non-recursive — the images folder is one level deep
    /// by design.
    private static func folderByteSize(at folder: URL) -> Int64 {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        return entries.reduce(into: Int64(0)) { sum, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { Int64($0) } ?? 0
            sum += size
        }
    }
}
