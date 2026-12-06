import Foundation
import os

public struct HTTPReply: Sendable {
    public var status: Int
    /// Keys in lower case.
    public var headers: [String: String]
    public var body: AsyncThrowingStream<Data, any Error>
    public init(status: Int, headers: [String: String], body: AsyncThrowingStream<Data, any Error>) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

/// The only way a provider reaches the network. Tests supply their own.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> HTTPReply
}

/// HTTPS to one fixed host over an ephemeral session: no cache, cookies or stored credentials, and no redirect is followed
/// (the key header could follow it).
public struct PinnedHostTransport: HTTPTransport {
    private let host: String
    private let session: URLSession

    /// One session per host for the life of the app: a session keeps its delegate until it is invalidated.
    static func shared(host: String) -> PinnedHostTransport {
        cache.withLock { transports in
            if let found = transports[host] { return found }
            let made = PinnedHostTransport(host: host)
            transports[host] = made
            return made
        }
    }
    private static let cache = OSAllocatedUnfairLock<[String: PinnedHostTransport]>(initialState: [:])

    public init(host: String, configuration: URLSessionConfiguration = .ephemeral) {
        self.host = host
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        // Idle time between bytes, not the whole answer.
        configuration.timeoutIntervalForRequest = 180
        // A server that keeps the connection alive with pings never goes idle; no answer takes this long.
        configuration.timeoutIntervalForResource = 1800
        session = URLSession(configuration: configuration, delegate: RefuseRedirects(), delegateQueue: nil)
    }

    public func send(_ request: URLRequest) async throws -> HTTPReply {
        guard let url = request.url, url.scheme == "https", url.host() == host, url.port == nil, url.user() == nil else {
            throw URLError(.unsupportedURL)
        }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            if let key = key as? String, let value = value as? String { headers[key.lowercased()] = value }
        }
        let body = AsyncThrowingStream<Data, any Error> { continuation in
            let task = Task {
                do {
                    var chunk = Data()
                    for try await byte in bytes {
                        chunk.append(byte)
                        if byte == 0x0A || chunk.count >= 4096 {
                            continuation.yield(chunk)
                            chunk = Data()
                        }
                    }
                    if !chunk.isEmpty { continuation.yield(chunk) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
                bytes.task.cancel()
            }
        }
        return HTTPReply(status: http.statusCode, headers: headers, body: body)
    }

    private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
