import AppCore
import CryptoKit
import Foundation
import Security

// Sign in with ChatGPT: OpenAI's documented way for an open-source app that runs on the user's own Mac to use the user's ChatGPT
// plan (OAuth with PKCE in the system browser, a loopback callback on 127.0.0.1, no client secret).
//
// WHAT THIS CODE DOES NOT KNOW. The 2026-12-05 research recorded the shape of the flow but not the client ID, the authorization,
// token and inference addresses, or whether Earmark needs OpenAI's approval first. None of that was guessed. It is one value,
// `ChatGPTSignInConfig.approved`, which is nil: until the owner fills it in from OpenAI's documentation after OpenAI has approved the
// app, the provider reports `needsApproval` and no sign-in can start. Nothing here ever uses another program's client ID.

/// Everything about OpenAI that must come from OpenAI. Held in exactly one place.
public struct ChatGPTSignInConfig: Sendable, Equatable {
    public var clientID: String
    /// Where the browser is sent (HTTPS).
    public var authorizationEndpoint: URL
    /// Where the code and the refresh token are exchanged (HTTPS).
    public var tokenEndpoint: URL
    /// The host that answers Responses requests made with the access token.
    public var inferenceHost: String
    public var scopes: [String]

    public init(clientID: String, authorizationEndpoint: URL, tokenEndpoint: URL, inferenceHost: String, scopes: [String]) {
        self.clientID = clientID
        self.authorizationEndpoint = authorizationEndpoint
        self.tokenEndpoint = tokenEndpoint
        self.inferenceHost = inferenceHost
        self.scopes = scopes
    }

    /// The path the browser returns to on `http://127.0.0.1:<port>`.
    public static let callbackPath = "/auth/callback"

    /// OWNER ACTION (plan section 11): nil until OpenAI has approved Earmark and its client ID and addresses have been copied from
    /// OpenAI's documentation. While nil, Sign in with ChatGPT shows "Needs OpenAI approval" and cannot be started. Never put
    /// another application's client ID here.
    public static let approved: ChatGPTSignInConfig? = nil

    var isUsable: Bool {
        guard !clientID.isEmpty, authorizationEndpoint.scheme == "https", tokenEndpoint.scheme == "https",
            tokenEndpoint.host() != nil, authorizationEndpoint.host() != nil
        else { return false }
        return !inferenceHost.isEmpty && inferenceHost.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }
    }
}

/// An access token and what keeps it fresh. It prints as "<redacted>".
public struct ChatGPTTokens: Codable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    var access: String
    var refresh: String?
    var expiresAt: Date
    public var description: String { "<redacted>" }
    public var debugDescription: String { "<redacted>" }
}

public protocol TokenStore: Sendable {
    func load() throws -> ChatGPTTokens?
    func save(_ tokens: ChatGPTTokens) throws
    func clear() throws
}

/// The tokens as one generic password in the login Keychain, beside (never inside) the API keys' items.
public struct KeychainTokenStore: TokenStore {
    private let service: String
    private static let account = "chatgpt-plan.tokens"
    public init(service: String) { self.service = service }

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: Self.account]
    }

    public func load() throws -> ChatGPTTokens? {
        var query = query
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, let tokens = try? JSONDecoder().decode(ChatGPTTokens.self, from: data)
        else { throw SecretStoreError.unreadable(status) }
        return tokens
    }

    public func save(_ tokens: ChatGPTTokens) throws {
        let data = (try? JSONEncoder().encode(tokens)) ?? Data()
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData] = data
            item[kSecAttrLabel] = "Earmark ChatGPT sign-in"
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw SecretStoreError.unwritable(status) }
    }

    public func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw SecretStoreError.unwritable(status) }
    }
}

/// A listener on the loopback address that receives the browser's one return request. `begin` returns when it is listening.
public protocol CallbackReceiver: Sendable {
    /// `state` is the value this sign-in sent: a request that does not carry it is not the browser's return and is ignored, so
    /// another program or web page cannot use up the one callback.
    func begin(path: String, state: String) async throws -> PendingCallback
}

public struct PendingCallback: Sendable {
    public var port: UInt16
    /// The request line of the browser's return ("GET /auth/callback?code=...&state=... HTTP/1.1").
    public var wait: @Sendable () async throws -> String
    public var close: @Sendable () -> Void
    public init(port: UInt16, wait: @escaping @Sendable () async throws -> String, close: @escaping @Sendable () -> Void) {
        self.port = port
        self.wait = wait
        self.close = close
    }
}

// MARK: Pure pieces

enum PKCE {
    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// 32 random bytes: a 43-character verifier.
    static func verifier(_ random: (Int) -> Data) -> String { base64URL(random(32)) }

    /// BASE64URL(SHA256(verifier)).
    static func challenge(for verifier: String) -> String { base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))) }
}

enum OAuthRequests {
    static func authorizationURL(config: ChatGPTSignInConfig, port: UInt16, challenge: String, state: String) -> URL? {
        guard var parts = URLComponents(url: config.authorizationEndpoint, resolvingAgainstBaseURL: false) else { return nil }
        var items = [
            URLQueryItem(name: "response_type", value: "code"), URLQueryItem(name: "client_id", value: config.clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI(port: port)), URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"), URLQueryItem(name: "state", value: state),
        ]
        if !config.scopes.isEmpty { items.append(URLQueryItem(name: "scope", value: config.scopes.joined(separator: " "))) }
        parts.queryItems = (parts.queryItems ?? []) + items
        return parts.url
    }

    static func redirectURI(port: UInt16) -> String { "http://127.0.0.1:\(port)\(ChatGPTSignInConfig.callbackPath)" }

    /// `application/x-www-form-urlencoded`.
    static func form(_ fields: [(String, String)]) -> Data {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let text = fields.map { name, value in
            "\(name)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&")
        return Data(text.utf8)
    }

    static func tokenRequest(config: ChatGPTSignInConfig, fields: [(String, String)]) -> URLRequest {
        var request = URLRequest(url: config.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "content-type")
        request.setValue("application/json", forHTTPHeaderField: "accept")
        request.httpBody = form(fields)
        return request
    }

    enum Callback: Equatable {
        case code(String, state: String)
        case denied
        case invalid
    }

    /// Reads the browser's return request line. Anything but a GET of the callback path with a code and a state is invalid.
    static func parseCallback(_ requestLine: String) -> Callback {
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 2, parts[0] == "GET", let target = URLComponents(string: "http://127.0.0.1" + parts[1]),
            target.path == ChatGPTSignInConfig.callbackPath
        else { return .invalid }
        let items = Dictionary(
            (target.queryItems ?? []).compactMap { item in item.value.map { (item.name, $0) } }, uniquingKeysWith: { first, _ in first })
        if items["error"] == "access_denied" { return .denied }
        guard items["error"] == nil, let code = items["code"], !code.isEmpty, let state = items["state"], !state.isEmpty else {
            return .invalid
        }
        return .code(code, state: state)
    }

    /// True for a GET of the callback path that carries exactly this sign-in's state (a code or an error).
    static func isReturn(_ requestLine: String, state: String) -> Bool {
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 2, parts[0] == "GET", let target = URLComponents(string: "http://127.0.0.1" + parts[1]),
            target.path == ChatGPTSignInConfig.callbackPath
        else { return false }
        return target.queryItems?.contains { $0.name == "state" && $0.value == state } == true
    }

    /// True when a failed token reply says the refresh token itself is no longer valid (`invalid_grant`).
    static func refreshTokenRejected(_ body: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
        if let code = object["error"] as? String { return code == "invalid_grant" }
        if let nested = object["error"] as? [String: Any] { return nested["code"] as? String == "invalid_grant" }
        return false
    }

    struct TokenReply: Decodable {
        var access_token: String?
        var refresh_token: String?
        var expires_in: Int?
    }

    /// The tokens in a token reply, or nil when it has no access token. A missing lifetime is taken as ten minutes.
    static func tokens(from body: Data, now: Date, keeping oldRefresh: String? = nil) -> ChatGPTTokens? {
        guard let reply = try? JSONDecoder().decode(TokenReply.self, from: body), let access = reply.access_token, !access.isEmpty
        else { return nil }
        let lifetime = max(0, reply.expires_in ?? 600)
        return ChatGPTTokens(access: access, refresh: reply.refresh_token ?? oldRefresh, expiresAt: now.addingTimeInterval(Double(lifetime)))
    }
}

// MARK: The sign-in

/// Sign in with ChatGPT: the browser flow, the stored tokens and their refresh. One instance is shared (the refresh is single-flight
/// and one sign-in runs at a time). Tests give it a fake receiver, a fake transport and an in-memory store.
public actor ChatGPTAuth {
    private let config: ChatGPTSignInConfig?
    private let store: any TokenStore
    private let transport: @Sendable (String) -> any HTTPTransport
    private let receiver: any CallbackReceiver
    private let openBrowser: @Sendable (URL) async -> Bool
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void
    private let random: @Sendable (Int) -> Data
    private let signInTimeout: Duration
    private var refreshing: Task<ChatGPTTokens, any Error>?
    private var signingIn = false

    /// `config` is `ChatGPTSignInConfig.approved` in the app: nil means OpenAI has not approved Earmark yet.
    public init(
        config: ChatGPTSignInConfig?, store: any TokenStore, receiver: any CallbackReceiver = LoopbackCallbackReceiver(),
        openBrowser: @escaping @Sendable (URL) async -> Bool,
        transport: (@Sendable (String) -> any HTTPTransport)? = nil, now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        random: @escaping @Sendable (Int) -> Data = ChatGPTAuth.systemRandom, signInTimeout: Duration = .seconds(300)
    ) {
        self.config = config
        self.store = store
        self.receiver = receiver
        self.openBrowser = openBrowser
        self.transport = transport ?? { PinnedHostTransport.shared(host: $0) }
        self.now = now
        self.sleep = sleep
        self.random = random
        self.signInTimeout = signInTimeout
    }

    public static let systemRandom: @Sendable (Int) -> Data = { count in
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }

    /// False until OpenAI's approval and the values from OpenAI's documentation are in `ChatGPTSignInConfig.approved`.
    public nonisolated var isConfigured: Bool { config?.isUsable == true }
    nonisolated var inferenceHost: String? { config?.inferenceHost }

    private func failure(_ issue: AIProviderIssue) -> IntelligenceError { .unavailable(.provider(.chatGPTPlan, issue)) }

    private func exchange(_ config: ChatGPTSignInConfig) -> HTTPExchange {
        HTTPExchange(provider: .chatGPTPlan, transport: transport(config.tokenEndpoint.host() ?? ""), sleep: sleep)
    }

    /// Whether tokens are stored. Throws only when the Keychain cannot be read.
    public func hasTokens() throws -> Bool { try store.load() != nil }

    public func signOut() { try? store.clear() }

    // MARK: Signing in

    public func signIn() async throws {
        guard let config, config.isUsable else { throw failure(.needsApproval) }
        guard !signingIn else { throw failure(.serviceError(code: "sign-in already open")) }
        signingIn = true
        defer { signingIn = false }

        let verifier = PKCE.verifier(random)
        let state = PKCE.base64URL(random(24))
        let pending: PendingCallback
        do {
            pending = try await receiver.begin(path: ChatGPTSignInConfig.callbackPath, state: state)
        } catch {
            throw failure(.serviceError(code: "listener"))
        }
        defer { pending.close() }
        guard
            let url = OAuthRequests.authorizationURL(
                config: config, port: pending.port, challenge: PKCE.challenge(for: verifier), state: state)
        else { throw failure(.serviceError(code: "address")) }
        guard await openBrowser(url) else { throw failure(.serviceError(code: "browser")) }

        let line = try await waitForReturn(pending)
        switch OAuthRequests.parseCallback(line) {
        case .denied: throw IntelligenceError.cancelled
        case .invalid: throw failure(.serviceError(code: "callback"))
        case .code(let code, let returned):
            // A return that does not carry the state this sign-in started with is not trusted.
            guard returned == state else { throw failure(.serviceError(code: "state")) }
            let fields = [
                ("grant_type", "authorization_code"), ("code", code), ("redirect_uri", OAuthRequests.redirectURI(port: pending.port)),
                ("client_id", config.clientID), ("code_verifier", verifier),
            ]
            let tokens = try await requestTokens(config: config, fields: fields, keeping: nil, refreshing: false)
            do { try store.save(tokens) } catch { throw failure(.keychainUnreadable) }
        }
    }

    private func waitForReturn(_ pending: PendingCallback) async throws -> String {
        let timeout = signInTimeout
        let sleep = sleep
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { try await pending.wait() }
            group.addTask {
                try await sleep(timeout)
                throw IntelligenceError.unavailable(.provider(.chatGPTPlan, .serviceError(code: "timeout")))
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw IntelligenceError.cancelled }
            return first
        }
    }

    // MARK: The access token

    /// A token valid for at least a minute. Refreshes when it is not, once however many ask; a refresh that OpenAI rejects clears
    /// the tokens (the user is signed out), one that fails for any other reason keeps them.
    func accessToken() async throws -> Secret {
        guard let config, config.isUsable else { throw failure(.needsApproval) }
        let current: ChatGPTTokens?
        do { current = try store.load() } catch { throw failure(.keychainUnreadable) }
        guard let current else { throw failure(.signedOut) }
        var tokens = current
        if current.expiresAt.timeIntervalSince(now()) <= 60 {
            let task: Task<ChatGPTTokens, any Error>
            if let running = refreshing {
                task = running
            } else {
                task = Task { try await self.refresh(current, config: config) }
                refreshing = task
            }
            do {
                tokens = try await task.value
                refreshing = nil
            } catch {
                refreshing = nil
                throw error
            }
        }
        guard let secret = Secret(tokens.access) else { throw failure(.serviceError(code: "token")) }
        return secret
    }

    private func refresh(_ old: ChatGPTTokens, config: ChatGPTSignInConfig) async throws -> ChatGPTTokens {
        guard let refreshToken = old.refresh else {
            try? store.clear()
            throw failure(.signedOut)
        }
        let fields = [("grant_type", "refresh_token"), ("refresh_token", refreshToken), ("client_id", config.clientID)]
        let tokens = try await requestTokens(config: config, fields: fields, keeping: refreshToken, refreshing: true)
        do { try store.save(tokens) } catch { throw failure(.keychainUnreadable) }
        return tokens
    }

    private func requestTokens(
        config: ChatGPTSignInConfig, fields: [(String, String)], keeping: String?, refreshing: Bool
    ) async throws -> ChatGPTTokens {
        let exchange = exchange(config)
        let reply: HTTPReply
        do {
            reply = try await exchange.transport.send(OAuthRequests.tokenRequest(config: config, fields: fields))
        } catch {
            throw exchange.mapped(error)
        }
        let body = await HTTPExchange.read(reply.body, limit: 65_536)
        try Task.checkCancellation()
        if reply.status == 200 {
            guard let tokens = OAuthRequests.tokens(from: body, now: now(), keeping: keeping) else {
                throw failure(.serviceError(code: "unreadable token reply"))
            }
            return tokens
        }
        if refreshing, reply.status == 401 || (reply.status == 400 && OAuthRequests.refreshTokenRejected(body)) {
            // OpenAI no longer accepts the refresh token: the user must sign in again. Any other 400 may be transient or ours.
            try? store.clear()
            throw failure(.signedOut)
        }
        if reply.status == 429 { throw failure(.rateLimited(retryAfter: HTTPExchange.retryAfter(reply.headers))) }
        throw failure(.serviceError(code: HTTPExchange.code("token", String(reply.status))))
    }
}
