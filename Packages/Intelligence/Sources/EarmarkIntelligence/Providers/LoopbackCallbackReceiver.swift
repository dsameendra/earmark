import AppCore
import Foundation
import Network

// MARK: The real loopback listener

/// Listens on 127.0.0.1 only, on a port the system picks, for the browser's one return request. It answers the browser with a short
/// page and keeps nothing. Not exercised by the tests (they use a fake receiver); the parts that matter, the request parsing and the
/// state check, are pure and tested.
public struct LoopbackCallbackReceiver: CallbackReceiver {
    public init() {}

    public func begin(path: String, state: String) async throws -> PendingCallback {
        let session = try LoopbackSession(path: path, state: state)
        let port = try await session.start()
        return PendingCallback(port: port, wait: { try await session.wait() }, close: { session.close() })
    }
}

private final class LoopbackSession: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "earmark.signin.loopback")
    private let path: String
    private let state: String
    private let lock = NSLock()
    private var line: String?
    private var waiter: CheckedContinuation<String, any Error>?
    private var ready: CheckedContinuation<UInt16, any Error>?
    private var closed = false

    init(path: String, state: String) throws {
        self.path = path
        self.state = state
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, any Error>) in
            lock.lock()
            ready = continuation
            lock.unlock()
            listener.stateUpdateHandler = { [self] state in
                switch state {
                case .ready:
                    if let port = listener.port?.rawValue { resumeReady(.success(port)) } else { resumeReady(.failure(URLError(.cannotConnectToHost))) }
                case .failed(let error): resumeReady(.failure(error))
                default: break
                }
            }
            listener.newConnectionHandler = { [self] connection in handle(connection) }
            listener.start(queue: queue)
        }
    }

    private func resumeReady(_ result: Result<UInt16, any Error>) {
        lock.lock()
        let continuation = ready
        ready = nil
        lock.unlock()
        continuation?.resume(with: result)
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [self] data, _, _, _ in
            let text = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
            let first = text.split(separator: "\r\n", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? ""
            let target = first.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            // Only the browser's return for this sign-in (right path and right state) is delivered; anything else gets a 404 and
            // the listener keeps waiting for the real one.
            let isReturn = (target == path || target.hasPrefix(path + "?")) && OAuthRequests.isReturn(first, state: state)
            if isReturn { deliver(first) }
            let body = isReturn ? "<html><body><p>You can close this window and return to Earmark.</p></body></html>" : ""
            let head = "HTTP/1.1 \(isReturn ? "200 OK" : "404 Not Found")\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n"
            connection.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private func deliver(_ request: String) {
        lock.lock()
        guard line == nil else {
            lock.unlock()
            return
        }
        line = request
        let continuation = waiter
        waiter = nil
        lock.unlock()
        continuation?.resume(returning: request)
    }

    func wait() async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, any Error>) in
                lock.lock()
                if let line {
                    lock.unlock()
                    continuation.resume(returning: line)
                } else if closed {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiter = continuation
                    lock.unlock()
                }
            }
        } onCancel: {
            close()
        }
    }

    func close() {
        lock.lock()
        closed = true
        let continuation = waiter
        waiter = nil
        lock.unlock()
        listener.cancel()
        continuation?.resume(throwing: CancellationError())
    }
}
