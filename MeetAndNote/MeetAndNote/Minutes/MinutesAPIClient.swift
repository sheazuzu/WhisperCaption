import Foundation

nonisolated struct MinutesAPIClient: Sendable {
    let http: any HTTPClient
    let credential: @Sendable (MinutesProvider) -> String

    init(http: any HTTPClient = MinutesHTTPClient(),
         environment: (@Sendable () -> [String: String])? = nil,
         storedKey: (@Sendable (MinutesProvider) -> String)? = nil) {
        self.http = http
        self.credential = { provider in
            MinutesCredentials.resolve(provider,
                environment: environment?() ?? ProcessInfo.processInfo.environment,
                storedKey: storedKey ?? { environment == nil ? KeychainStore.read(account: MinutesCredentials.account(for: $0)) : "" })
        }
    }

    func hasCredential(for provider: MinutesProvider) -> Bool {
        !credential(provider).isEmpty
    }

    func complete(system: String, user: String, selection: MinutesSelection) async throws -> (MinutesDocument, String) {
        try Task.checkCancellation()
        let request = try makeRequest(system: system, user: user, selection: selection)
        for attempt in 0...1 {
            try Task.checkCancellation()
            let data: Data
            let response: URLResponse
            let started = ContinuousClock.now
            Log.diagnostics.record(.requestStarted, level: .debug, selection: selection, metrics: [.attempt: attempt + 1])
            do { (data, response) = try await http.data(for: request) }
            catch {
                Log.diagnostics.record(.requestFailed, level: .error, selection: selection, error: error,
                    metrics: [.attempt: attempt + 1, .elapsedMS: MinutesGenerator.milliseconds(since: started)])
                if let safeError = error as? MinutesError { throw safeError }
                if error is CancellationError { throw error }
                try Task.checkCancellation()
                throw MinutesError.network("网络中断或超时；为避免重复计费，未自动重新提交。")
            }
            guard let response = response as? HTTPURLResponse else { throw MinutesError.invalidResponse }
            guard response.url == selection.provider.endpoint, data.count <= MinutesHTTPClient.maximumResponseBytes else { throw MinutesError.invalidResponse }
            Log.diagnostics.record(.requestCompleted, level: response.statusCode >= 400 ? .warning : .info,
                selection: selection, metrics: [.httpStatus: response.statusCode, .attempt: attempt + 1,
                    .responseBytes: data.count, .elapsedMS: MinutesGenerator.milliseconds(since: started)])
            if response.statusCode == 429 || [500, 502, 503, 504].contains(response.statusCode) {
                if attempt == 0 {
                    Log.diagnostics.record(.requestRetry, level: .warning, selection: selection, metrics: [.httpStatus: response.statusCode])
                    try await Task.sleep(for: .seconds(2)); continue
                }
                throw MinutesError.network("模型服务繁忙或限流，请稍后重试。")
            }
            switch response.statusCode {
            case 200...299:
                do { return try decode(data, provider: selection.provider) }
                catch {
                    Log.diagnostics.record(.validationFailed, level: .error, selection: selection, error: error)
                    throw error
                }
            case 401, 403: throw MinutesError.missingConfiguration("认证失败，请在设置 → 会议纪要中检查此服务的 API Key 和访问权限。")
            case 402: throw MinutesError.network("模型服务余额或额度不足。")
            case 400, 404, 422: throw MinutesError.network("模型或请求能力不可用，请更新应用或选择其他服务。")
            default: throw MinutesError.network("模型服务请求未成功；会议转写未被修改。")
            }
        }
        throw MinutesError.invalidResponse
    }

    func makeRequest(system: String, user: String, selection: MinutesSelection) throws -> URLRequest {
        try selection.validate()
        guard let model = selection.model else { throw MinutesError.invalidResponse }
        let key = credential(selection.provider)
        guard !key.isEmpty, !key.contains("\n"), !key.contains("\r") else {
            throw MinutesError.missingConfiguration("请在设置 → 会议纪要中配置 \(selection.provider.displayName) API Key。")
        }
        guard system.utf8.count + user.utf8.count + 8_192 <= model.inputByteLimit else { throw MinutesError.budgetExceeded }
        let messages = [["role": "system", "content": system], ["role": "user", "content": user]]
        var body: [String: Any] = ["model": selection.modelID]
        if selection.provider == .openai {
            body["input"] = messages
            body["max_output_tokens"] = model.outputTokens
            body["store"] = false
            body["text"] = ["format": ["type": "json_schema", "name": "meeting_minutes", "strict": true, "schema": Self.documentSchema]]
        } else {
            body["messages"] = messages
            body["stream"] = false
            body["max_tokens"] = model.outputTokens
            if selection.provider == .deepseek {
                body["thinking"] = ["type": "disabled"]
                body["response_format"] = ["type": "json_object"]
            } else {
                body["response_format"] = ["type": "json_schema", "json_schema": ["name": "meeting_minutes", "strict": true, "schema": Self.documentSchema]]
                body["provider"] = ["require_parameters": true, "allow_fallbacks": false, "data_collection": "deny"]
            }
        }
        var request = URLRequest(url: selection.provider.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    private func decode(_ data: Data, provider: MinutesProvider) throws -> (MinutesDocument, String) {
        guard let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = envelope["model"] as? String, !model.isEmpty, model.utf8.count <= 200 else { throw MinutesError.invalidResponse }
        let text: String
        if provider == .openai {
            guard envelope["status"] as? String == "completed" else { throw MinutesError.incompleteResponse }
            guard let output = envelope["output"] as? [[String: Any]] else { throw MinutesError.invalidResponse }
            var texts: [String] = []
            for item in output {
                guard let type = item["type"] as? String else { throw MinutesError.invalidResponse }
                if type == "reasoning" { continue }
                guard type == "message", let parts = item["content"] as? [[String: Any]] else { throw MinutesError.unsupportedOutput }
                for part in parts {
                    guard part["type"] as? String == "output_text", let value = part["text"] as? String else { throw MinutesError.unsupportedOutput }
                    texts.append(value)
                }
            }
            text = texts.joined()
        } else {
            guard let choices = envelope["choices"] as? [[String: Any]], choices.count == 1,
                  let reason = choices[0]["finish_reason"] as? String else { throw MinutesError.invalidResponse }
            if reason == "length" { throw MinutesError.incompleteResponse }
            guard reason == "stop" else { throw MinutesError.unsupportedOutput }
            guard let message = choices[0]["message"] as? [String: Any] else { throw MinutesError.invalidResponse }
            guard Self.isEmptyToolCalls(message["tool_calls"]),
                  message["function_call"] == nil || message["function_call"] is NSNull,
                  Self.isEmptyRefusal(message["refusal"]) else { throw MinutesError.unsupportedOutput }
            guard let value = message["content"] as? String else { throw MinutesError.invalidDocument }
            text = value
        }
        return (try MinutesDocumentDecoder.decode(text), model)
    }

    private static func isEmptyToolCalls(_ value: Any?) -> Bool {
        value == nil || value is NSNull || (value as? [Any])?.isEmpty == true
    }

    private static func isEmptyRefusal(_ value: Any?) -> Bool {
        value == nil || value is NSNull || (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
    }

    static var documentSchema: [String: Any] {
        let strings: [String: Any] = ["type": "array", "items": ["type": "string"]]
        let properties: [String: Any] = [
            "kind": ["type": "string", "enum": ["heading", "paragraph", "list", "table"]],
            "semantic": ["type": "string", "enum": ["discussion", "decision", "action", "background", "uncertain"]],
            "text": ["type": "string"], "items": strings, "headers": strings,
            "rows": ["type": "array", "items": strings], "sourceIDs": strings
        ]
        let block: [String: Any] = ["type": "object", "properties": properties,
                                    "required": properties.keys.sorted(), "additionalProperties": false]
        return ["type": "object", "properties": ["blocks": ["type": "array", "items": block]],
                "required": ["blocks"], "additionalProperties": false]
    }
}
