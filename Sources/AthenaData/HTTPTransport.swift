import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Minimal async HTTP abstraction, so tests never touch the network.
public protocol HTTPTransport: Sendable {
    func get(_ url: URL, headers: [String: String]) async throws -> (Data, HTTPURLResponse)
}

/// `URLSession`-backed `HTTPTransport`, the default for vendor adapters such
/// as `YahooDataSource`.
///
/// Excluded from the strict coverage gate in `scripts/coverage.sh`: `get`
/// needs a real network, so only the opt-in live test
/// (`ATHENA_LIVE_TESTS=1`) exercises it.
public struct URLSessionTransport: HTTPTransport {
    public let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func get(_ url: URL, headers: [String: String]) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        // The completion-handler API works on every supported platform,
        // including swift-corelibs-foundation on Linux.
        return try await withCheckedThrowingContinuation { continuation in
            session.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let http = response as? HTTPURLResponse {
                    continuation.resume(returning: (data ?? Data(), http))
                } else {
                    continuation.resume(throwing: URLError(.badServerResponse))
                }
            }.resume()
        }
    }
}
