import Foundation

typealias JSONObject = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func text(_ key: String) -> String { self[key] as? String ?? "" }
    func rows(_ key: String) -> [JSONObject] { self[key] as? [JSONObject] ?? [] }
    func obj(_ key: String) -> JSONObject { self[key] as? JSONObject ?? [:] }
    func flag(_ key: String) -> Bool { self[key] as? Bool ?? false }
    func number(_ key: String) -> Int { self[key] as? Int ?? 0 }
}

enum HostError: LocalizedError {
    case unavailable(String)
    case rejected(Int, String)
    case invalidResponse
    case uncertain

    var errorDescription: String? {
        switch self {
        case .unavailable(let message), .rejected(_, let message): return message
        case .invalidResponse: return "The local host sent an invalid response."
        case .uncertain: return "Check delivery before sending another change."
        }
    }

    var isDefinitiveRejection: Bool {
        guard case let .rejected(status, _) = self else { return false }
        return (400..<500).contains(status) && ![401, 403, 408, 429].contains(status)
    }
}

struct HostEndpoint {
    let origin: URL
    fileprivate let token: String

    init(launchLine: String) throws {
        guard let parts = URLComponents(string: launchLine),
              parts.scheme == "http", parts.host == "127.0.0.1",
              let port = parts.port, (1...65535).contains(port),
              let token = parts.fragment, token.utf8.count == 43,
              token.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                  || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else {
            throw HostError.invalidResponse
        }
        let origin = "http://127.0.0.1:\(port)"
        guard launchLine == "\(origin)/#\(token)", let url = URL(string: origin) else {
            throw HostError.invalidResponse
        }
        self.origin = url
        self.token = token
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

final class HostClient {
    private let endpoint: HostEndpoint
    private let session: URLSession

    init(endpoint: HostEndpoint) {
        self.endpoint = endpoint
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0,
        ]
        configuration.timeoutIntervalForRequest = 35
        configuration.timeoutIntervalForResource = 45
        session = URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func close() { session.invalidateAndCancel() }

    func state() async throws -> JSONObject {
        try await send("state", nil)
    }

    func command(_ body: Data) async throws -> (result: JSONObject, state: JSONObject) {
        let envelope = try await send("command", body)
        guard let result = envelope["result"] as? JSONObject, let state = envelope["state"] as? JSONObject else {
            throw HostError.invalidResponse
        }
        return (result, state)
    }

    private func send(_ path: String, _ body: Data?) async throws -> JSONObject {
        let url = endpoint.origin.appendingPathComponent("api").appendingPathComponent(path)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(endpoint.origin.absoluteString, forHTTPHeaderField: "Origin")
        }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse,
              response.url == url,
              response.mimeType == "application/json",
              let object = try JSONSerialization.jsonObject(with: data) as? JSONObject else {
            throw HostError.invalidResponse
        }
        guard response.statusCode == 200 else {
            let message = object.text("error")
            guard !message.isEmpty else { throw HostError.invalidResponse }
            throw HostError.rejected(response.statusCode, message)
        }
        return object
    }
}
