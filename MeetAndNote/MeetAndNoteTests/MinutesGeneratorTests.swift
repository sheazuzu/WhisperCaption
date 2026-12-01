import Foundation
import Testing
@testable import MeetAndNote

@Suite("Minutes generation")
struct MinutesGeneratorTests {
    private func snapshot(count: Int = 1, size: Int = 30) throws -> TranscriptSnapshot {
        var config = MinutesConfiguration()
        config.context.client = "客户背景"
        config.formatTemplate = "# 风险优先\n## 交付"
        config.additionalPrompt = "只写明确内容"
        let captions = (0..<count).map { i in
            Caption(source: .system, text: "segment-\(i):" + String(repeating: "a", count: size), isFinal: true,
                    startedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(i)))
        }
        return try TranscriptSnapshot(sessionID: "generator-test", sessionCreatedAt: Date(timeIntervalSince1970: 1_700_000_000), captions: captions, configuration: config)
    }

    @Test("DeepSeek live synthetic meeting (explicit opt-in only)",
          .enabled(if: ProcessInfo.processInfo.environment["WC_MINUTES_LIVE_TEST"] == "1"))
    func deepSeekLiveSyntheticMeeting() async throws {
        let client = MinutesAPIClient(environment: { [:] }, storedKey: {
            KeychainStore.read(account: MinutesCredentials.account(for: $0))
        })
        guard client.hasCredential(for: .deepseek) else {
            throw MinutesError.missingConfiguration("联调进程无法读取 DeepSeek Keychain 密钥；未发送请求。")
        }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var config = MinutesConfiguration()
        config.context.title = "虚构项目交付讨论（接口验证）"
        config.context.client = "合成客户，仅用于测试"
        config.context.participants = "测试成员甲、测试成员乙，均为虚构"
        config.additionalPrompt = "使用中文。保留明确决策、行动项和待确认问题，不臆测日期。"
        let lines = [
            "测试成员甲：本次讨论虚构项目的演示计划。决定先完成一个演示版本，再评估后续需求。",
            "测试成员乙：我负责准备演示材料，截止时间尚未确定。",
            "测试成员甲：确认由测试成员乙准备演示材料。下一次讨论再确定截止时间。"
        ]
        let captions = lines.enumerated().map { index, text in
            Caption(source: .system, text: text, isFinal: true,
                    startedAt: start.addingTimeInterval(Double(index * 10)))
        }
        let snapshot = try TranscriptSnapshot(sessionID: "synthetic-live-check", sessionCreatedAt: start,
                                              captions: captions, configuration: config)
        let result = try await MinutesGenerator(client: client).generate(snapshot: snapshot,
            selection: .init(provider: .deepseek), progress: { _ in })
        try result.validate()
        #expect(result.providerID == "deepseek")
        #expect(result.inputFingerprint == snapshot.fingerprint)
        #expect(!result.document.blocks.isEmpty)
        #expect(!result.sources.isEmpty)
        #expect(result.document.blocks.contains { $0.semantic == .decision || $0.semantic == .action })
        let markdown = try MinutesMarkdown.render(result)
        #expect(!markdown.isEmpty)
    }

    @Test("Short meetings include exact context and use the selected protocol", arguments: MinutesProvider.allCases)
    func shortMeeting(provider: MinutesProvider) async throws {
        let snapshot = try snapshot()
        let http = EchoMinutesHTTP()
        let generator = MinutesGenerator(client: MinutesAPIClient(http: http, environment: { [provider.keyEnvironmentVariable: "fixture"] }))
        let result = try await generator.generate(snapshot: snapshot, selection: .init(provider: provider), progress: { _ in })
        #expect(result.inputFingerprint == snapshot.fingerprint)
        #expect(result.providerID == provider.rawValue)
        #expect(result.sources.map(\.id) == snapshot.sources.map(\.id))
        let requests = await http.requests
        #expect(requests.count == 1)
        let user = try EchoMinutesHTTP.userPayload(requests[0])
        #expect(user.contains("客户背景"))
        #expect(user.contains("风险优先"))
        #expect(user.contains("只写明确内容"))
        #expect(user.contains(snapshot.sources[0].text))
    }

    @Test("Long meetings cover all segments including the last, then merge")
    func completeLongMeeting() async throws {
        let snapshot = try snapshot(count: 8, size: 10_000)
        let http = EchoMinutesHTTP()
        let generator = MinutesGenerator(client: MinutesAPIClient(http: http, environment: { ["OPENROUTER_API_KEY": "fixture"] }))
        let result = try await generator.generate(snapshot: snapshot, selection: .init(provider: .openrouter), progress: { _ in })
        let requests = await http.requests
        #expect(requests.count >= 3)
        let payloads = try requests.map { try EchoMinutesHTTP.userPayload($0) }
        for source in snapshot.sources { #expect(payloads.contains { $0.contains(source.text) }) }
        #expect(!result.document.blocks.isEmpty)
        #expect(requests.allSatisfy { $0.url == MinutesProvider.openrouter.endpoint })
    }

    @Test("DeepSeek handles a 100 KB-class meeting in a single request")
    func deepSeekSingleRequest() async throws {
        let snapshot = try snapshot(count: 8, size: 15_000)
        let http = EchoMinutesHTTP()
        let generator = MinutesGenerator(client: MinutesAPIClient(http: http, environment: { ["DEEPSEEK_API_KEY": "fixture"] }))
        _ = try await generator.generate(snapshot: snapshot, selection: .init(), progress: { _ in })
        #expect(await http.requests.count == 1)
    }

    @Test("Oversized individual segments fail before any request")
    func oversizedInput() async throws {
        let snapshot = try snapshot(size: 80_000)
        let http = EchoMinutesHTTP()
        let generator = MinutesGenerator(client: MinutesAPIClient(http: http, environment: { ["OPENROUTER_API_KEY": "fixture"] }))
        await #expect(throws: MinutesError.self) { _ = try await generator.generate(snapshot: snapshot, selection: .init(provider: .openrouter), progress: { _ in }) }
        #expect(await http.requests.isEmpty)
    }

    @Test("Unknown evidence IDs never become a saved success")
    func invalidCitation() async throws {
        let snapshot = try snapshot()
        let http = EchoMinutesHTTP(invalidCitation: true)
        let generator = MinutesGenerator(client: MinutesAPIClient(http: http, environment: { ["DEEPSEEK_API_KEY": "fixture"] }))
        await #expect(throws: MinutesError.self) { _ = try await generator.generate(snapshot: snapshot, selection: .init(), progress: { _ in }) }
    }
    @Test("Duplicate and lowercase citation IDs from the model are normalized end to end")
    func duplicateCitationGeneration() async throws {
        let snapshot = try snapshot()
        let http = EchoMinutesHTTP(duplicateCitation: true)
        let generator = MinutesGenerator(client: MinutesAPIClient(http: http, environment: { ["DEEPSEEK_API_KEY": "fixture"] }))
        let result = try await generator.generate(snapshot: snapshot, selection: .init(), progress: { _ in })
        #expect(result.document.blocks[0].sourceIDs == [snapshot.sources[0].id])
        try result.validate()
    }
    @Test("Truncated segment output is split and retried instead of failing")
    func truncatedSegmentIsSplit() async throws {
        let snapshot = try snapshot(count: 4)
        let http = EchoMinutesHTTP(truncateAboveSources: 1)
        let generator = MinutesGenerator(client: MinutesAPIClient(http: http, environment: { ["DEEPSEEK_API_KEY": "fixture"] }))
        let result = try await generator.generate(snapshot: snapshot, selection: .init(), progress: { _ in })
        try result.validate()
        let payloads = try await http.requests.map { try EchoMinutesHTTP.userPayload($0) }
        for source in snapshot.sources { #expect(payloads.contains { $0.contains(source.text) }) }
        #expect(payloads.allSatisfy { $0.contains("maxSourceIDsPerBlock") })
    }
}

private actor EchoMinutesHTTP: HTTPClient {
    private(set) var requests: [URLRequest] = []
    let invalidCitation: Bool
    let duplicateCitation: Bool
    let truncateAboveSources: Int
    init(invalidCitation: Bool = false, duplicateCitation: Bool = false, truncateAboveSources: Int = .max) {
        self.invalidCitation = invalidCitation
        self.duplicateCitation = duplicateCitation
        self.truncateAboveSources = truncateAboveSources
    }

    static func userPayload(_ request: URLRequest) throws -> String {
        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
        let messages = (body["messages"] ?? body["input"]) as! [[String: String]]
        return messages.last!["content"]!
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
        let payload = try JSONSerialization.jsonObject(with: Data(Self.userPayload(request).utf8)) as! [String: Any]
        let sources = payload["sources"] as! [[String: Any]]
        let extracting = (payload["partialDocuments"] as? [Any])?.isEmpty ?? true
        if extracting, sources.count > truncateAboveSources {
            let truncated: [String: Any] = ["model": body["model"]!, "choices": [["finish_reason": "length", "message": ["content": "{\"blocks\":["]]]]
            return (try JSONSerialization.data(withJSONObject: truncated), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let ids = sources.prefix(1).compactMap { $0["id"] as? String }
        let cited = invalidCitation ? [UUID().uuidString] : duplicateCitation ? ids + ids.map { $0.lowercased() } : ids
        let block: [String: Any] = ["kind": "paragraph", "semantic": "discussion", "text": "总结结果", "items": [], "headers": [], "rows": [], "sourceIDs": cited]
        let document = String(decoding: try JSONSerialization.data(withJSONObject: ["blocks": [block]]), as: UTF8.self)
        let envelope: [String: Any]
        if request.url == MinutesProvider.openai.endpoint {
            envelope = ["model": body["model"]!, "status": "completed", "output": [["type": "message", "content": [["type": "output_text", "text": document]]]]]
        } else {
            envelope = ["model": body["model"]!, "choices": [["finish_reason": "stop", "message": ["content": document]]]]
        }
        return (try JSONSerialization.data(withJSONObject: envelope), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}
