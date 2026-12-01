import Foundation

nonisolated struct MinutesHTTPClient: HTTPClient {
    static let maximumResponseBytes = 1_048_576

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        guard request.httpMethod == "POST", let url = request.url,
              MinutesProvider.allCases.contains(where: { $0.endpoint == url }),
              url.user == nil, url.password == nil else { throw MinutesError.unsafePath }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 300
        configuration.timeoutIntervalForResource = 360
        let delegate = MinutesNetworkDelegate()
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await withTaskCancellationHandler {
            let (bytes, response) = try await session.bytes(for: request)
            guard response.url == url else { throw MinutesError.unsafePath }
            guard response.expectedContentLength <= Self.maximumResponseBytes else { throw MinutesError.budgetExceeded }
            var data = Data()
            data.reserveCapacity(min(max(Int(response.expectedContentLength), 0), Self.maximumResponseBytes))
            for try await byte in bytes {
                if data.count >= Self.maximumResponseBytes { throw MinutesError.budgetExceeded }
                if data.count % 4_096 == 0 { try Task.checkCancellation() }
                data.append(byte)
            }
            try Task.checkCancellation()
            return (data, response)
        } onCancel: { session.invalidateAndCancel() }
    }
}

nonisolated private final class MinutesNetworkDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
