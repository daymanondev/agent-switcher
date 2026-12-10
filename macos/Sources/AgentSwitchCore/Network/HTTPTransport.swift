import Foundation

public struct HTTPResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }

    public func headerValue(_ name: String) -> String? {
        let target = name.lowercased()
        return headers.first { $0.key.lowercased() == target }?.value
    }
}

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> HTTPResponse
}

public final class URLSessionHTTPTransport: HTTPTransport, @unchecked Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest) async throws -> HTTPResponse {
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch let urlError as URLError {
            if urlError.code == .timedOut {
                throw AgentSwitchError.networkError("Request timed out for \(request.url?.path ?? "endpoint")")
            }
            throw AgentSwitchError.networkError(urlError.localizedDescription)
        } catch {
            throw AgentSwitchError.networkError(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw AgentSwitchError.networkError("Invalid non-HTTP response")
        }

        var normalizedHeaders: [String: String] = [:]
        for (key, value) in httpResponse.allHeaderFields {
            if let k = key as? String, let v = value as? String {
                normalizedHeaders[k] = v
            }
        }
        return HTTPResponse(statusCode: httpResponse.statusCode, headers: normalizedHeaders, body: data)
    }
}

public func formURLEncodedBody(_ params: [(String, String)]) -> Data {
    var components = URLComponents()
    components.queryItems = params.map { URLQueryItem(name: $0.0, value: $0.1) }
    let encoded = components.percentEncodedQuery ?? ""
    return Data(encoded.utf8)
}
