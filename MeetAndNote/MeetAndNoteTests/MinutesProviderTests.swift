import Foundation
import Testing
@testable import MeetAndNote

@Suite("Minutes provider contracts")
struct MinutesProviderTests {
    private func client(_ mock: MockHTTPClient) -> MinutesAPIClient {
        MinutesAPIClient(http: mock, environment: {
            ["DEEPSEEK_API_KEY": "test-deepseek", "OPENAI_API_KEY": "test-openai", "OPENROUTER_API_KEY": "test-router"]
        })
    }

    @Test("Saved keys override environment without crossing provider accounts", arguments: MinutesProvider.allCases)
    func savedKeyPriority(provider: MinutesProvider) throws {
        let api = MinutesAPIClient(http: MockHTTPClient(), environment: {
            [provider.keyEnvironmentVariable: "environment-fixture"]
        }, storedKey: { "saved-" + $0.rawValue })
        let request = try api.makeRequest(system: "JSON", user: "fixture", selection: .init(provider: provider))
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer saved-\(provider.rawValue)")
        #expect(api.hasCredential(for: provider))
        #expect(MinutesCredentials.resolve(provider, environment: [provider.keyEnvironmentVariable: "fallback"], storedKey: { _ in "" }) == "fallback")
        #expect(MinutesCredentials.resolve(provider, environment: [:], storedKey: { _ in "" }).isEmpty)
        #expect(Set(MinutesProvider.allCases.map { MinutesCredentials.account(for: $0) }).count == 3)
    }

    @Test("Invalid saved keys cannot inject request headers", arguments: ["key\r\nInjected: bad", "key\r", "key\n", "key\tvalue", "key\0value", "key\u{2028}value", "key value"])
    func rejectsKeyHeaderInjection(key: String) throws {
        let api = MinutesAPIClient(http: MockHTTPClient(), environment: { [:] }, storedKey: { _ in key })
        #expect(!api.hasCredential(for: .deepseek))
        #expect(throws: MinutesError.self) { _ = try api.makeRequest(system: "JSON", user: "fixture", selection: .init()) }
        #expect(MinutesCredentials.normalizedKey(key) == nil)
        #expect(MinutesCredentials.resolve(.deepseek, environment: ["DEEPSEEK_API_KEY": key], storedKey: { _ in "" }).isEmpty)
    }

    @Test("Credential normalization allows trimming outer spaces and clearing")
    func credentialNormalization() {
        #expect(MinutesCredentials.normalizedKey("  synthetic-key  ") == "synthetic-key")
        #expect(MinutesCredentials.normalizedKey("") == "")
        #expect(MinutesCredentials.normalizedKey(String(repeating: "a", count: 8_193)) == nil)
    }

    @Test("Providers never share authentication and use model-specific protocols", arguments: MinutesProvider.allCases)
    func requestContracts(provider: MinutesProvider) throws {
        let request = try client(MockHTTPClient()).makeRequest(system: "Return JSON", user: "synthetic fixture", selection: .init(provider: provider))
        #expect(request.url == provider.endpoint)
        #expect(request.httpMethod == "POST")
        let expected = provider == .deepseek ? "test-deepseek" : provider == .openai ? "test-openai" : "test-router"
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(expected)")
        let body = try #require(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
        #expect(body["model"] as? String == provider.models[0].id)
        #expect(body["tools"] == nil)
        if provider == .openai {
            #expect(body["input"] != nil)
            #expect(body["messages"] == nil)
            #expect(body["store"] as? Bool == false)
            #expect(body["max_output_tokens"] as? Int == provider.models[0].outputTokens)
        } else {
            #expect(body["messages"] != nil)
            #expect(body["max_tokens"] as? Int == provider.models[0].outputTokens)
            if provider == .deepseek {
                #expect((body["thinking"] as? [String: String])?["type"] == "disabled")
                #expect((body["response_format"] as? [String: String])?["type"] == "json_object")
            } else {
                let routing = try #require(body["provider"] as? [String: Any])
                #expect(routing["allow_fallbacks"] as? Bool == false)
                #expect(routing["require_parameters"] as? Bool == true)
                #expect(routing["data_collection"] as? String == "deny")
            }
        }
        #expect(!(String(decoding: request.httpBody!, as: UTF8.self).contains(expected)))
    }

    @Test("Unknown models, TokenHub and missing keys never generate requests")
    func invalidConfiguration() async throws {
        let mock = MockHTTPClient()
        let api = MinutesAPIClient(http: mock, environment: { [:] })
        #expect(MinutesProvider(rawValue: "tokenhub") == nil)
        #expect(throws: MinutesError.self) { try MinutesSelection(provider: .openai, modelID: "unknown").validate() }
        await #expect(throws: MinutesError.self) { _ = try await api.complete(system: "JSON", user: "fixture", selection: .init()) }
        #expect(mock.requestCount == 0)
    }

    @Test("Truncated or refused outputs are not successful documents", arguments: ["length", "content_filter", "tool_calls"])
    func invalidFinish(reason: String) async throws {
        let mock = MockHTTPClient()
        mock.enqueueJSON(["model": "deepseek-flash", "choices": [["finish_reason": reason, "message": ["content": "{\"blocks\":[]}"]]]])
        await #expect(throws: MinutesError.self) { _ = try await client(mock).complete(system: "JSON", user: "fixture", selection: .init()) }
        #expect(mock.requestCount == 1)
    }

    @Test("Empty optional chat fields are compatible without accepting tool calls", arguments: ["missing", "null", "empty"])
    func emptyOptionalFields(mode: String) async throws {
        let document = MinutesDocument(blocks: [.init(kind: .heading, semantic: .decision, text: "明确决策",
            items: [], headers: [], rows: [], sourceIDs: [])])
        var message: [String: Any] = ["content": String(decoding: try JSONEncoder().encode(document), as: UTF8.self)]
        if mode == "null" {
            message["tool_calls"] = NSNull()
            message["refusal"] = NSNull()
            message["function_call"] = NSNull()
        } else if mode == "empty" {
            message["tool_calls"] = [Any]()
            message["refusal"] = ""
        }
        let mock = MockHTTPClient()
        mock.enqueueJSON(["model": "deepseek-flash", "choices": [["finish_reason": "stop", "message": message]]])
        let (result, _) = try await client(mock).complete(system: "JSON", user: "fixture", selection: .init())
        try result.validated(sources: [])
        #expect(result == document)
        #expect(mock.requestCount == 1)
    }

    @Test("Nonempty and malformed optional fields remain rejected", arguments: ["tools", "refusal", "legacy", "wrongType"])
    func rejectsUnexpectedOutputs(mode: String) async throws {
        var message: [String: Any] = ["content": "{\"blocks\":[]}"]
        switch mode {
        case "tools": message["tool_calls"] = [["id": "untrusted"]]
        case "refusal": message["refusal"] = "private server text"
        case "legacy": message["function_call"] = ["name": "untrusted"]
        default: message["tool_calls"] = ""
        }
        let mock = MockHTTPClient()
        mock.enqueueJSON(["model": "deepseek-flash", "choices": [["finish_reason": "stop", "message": message]]])
        do {
            _ = try await client(mock).complete(system: "JSON", user: "fixture", selection: .init())
            Issue.record("Expected unsupported output")
        } catch MinutesError.unsupportedOutput {}
        #expect(mock.requestCount == 1)
    }

    @Test("Truncation and malformed JSON have distinct safe error messages", arguments: ["truncated", "json"])
    func distinctFailureReasons(mode: String) async throws {
        let mock = MockHTTPClient()
        mock.enqueueJSON(["model": "deepseek-flash", "choices": [["finish_reason": mode == "truncated" ? "length" : "stop",
            "message": ["content": "PRIVATE_INVALID_RESPONSE"]]]])
        do {
            _ = try await client(mock).complete(system: "JSON", user: "fixture", selection: .init())
            Issue.record("Expected failure")
        } catch let error as MinutesError {
            switch error {
            case .incompleteResponse: #expect(mode == "truncated")
            case .documentStructure(let block, let field):
                #expect(mode == "json")
                #expect(block == 0)
                #expect(field == .json)
            default: Issue.record("Wrong failure category")
            }
            #expect(!error.localizedDescription.contains("PRIVATE_INVALID_RESPONSE"))
        }
        #expect(mock.requestCount == 1)
    }

    @Test("Authentication errors are not retried and do not expose the server body")
    func safeAuthenticationFailure() async throws {
        let mock = MockHTTPClient()
        mock.enqueue(.status(401, body: Data("private transcript leaked by server".utf8)))
        do { _ = try await client(mock).complete(system: "JSON", user: "fixture", selection: .init()); Issue.record("Expected failure") }
        catch { #expect(!error.localizedDescription.contains("private transcript")) }
        #expect(mock.requestCount == 1)
    }

    @Test("A transient failure is retried at most once")
    func boundedRetry() async throws {
        let mock = MockHTTPClient()
        mock.enqueue(.status(503))
        mock.enqueue(.status(503))
        await #expect(throws: MinutesError.self) { _ = try await client(mock).complete(system: "JSON", user: "fixture", selection: .init()) }
        #expect(mock.requestCount == 2)
    }

    @Test("Transport timeouts are not automatically resubmitted")
    func noTimeoutRetry() async throws {
        let mock = MockHTTPClient()
        mock.enqueue(.transportError(URLError(.timedOut)))
        await #expect(throws: MinutesError.self) { _ = try await client(mock).complete(system: "JSON", user: "fixture", selection: .init()) }
        #expect(mock.requestCount == 1)
    }

    @Test("Dedicated transport rejects unapproved targets without network access")
    func rejectsCustomTargets() async {
        var request = URLRequest(url: URL(string: "http://127.0.0.1/private")!)
        request.httpMethod = "POST"
        await #expect(throws: MinutesError.self) { _ = try await MinutesHTTPClient().data(for: request) }
    }
}
