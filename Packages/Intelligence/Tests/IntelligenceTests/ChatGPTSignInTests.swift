import AppCore
import Foundation
import Testing
import os

@testable import EarmarkIntelligence

// Sign in with ChatGPT, against fakes only: a fake receiver (no socket), a fake transport (no network), an in-memory token store (no
// Keychain) and a browser that only records the address it was asked to open. OpenAI is never contacted. The configuration used here
// is invented for the tests; the app's own is nil (`ChatGPTSignInConfig.approved`).

private let testConfig = ChatGPTSignInConfig(
    clientID: "test-client", authorizationEndpoint: URL(string: "https://auth.example.test/authorize")!,
    tokenEndpoint: URL(string: "https://auth.example.test/token")!, inferenceHost: "inference.example.test", scopes: ["a", "b"])

private let t0 = Date(timeIntervalSince1970: 1_000_000)

final class MemoryTokens: TokenStore, Sendable {
    private let state = OSAllocatedUnfairLock<ChatGPTTokens?>(initialState: nil)
    private let broken = OSAllocatedUnfairLock(initialState: false)
    init(_ tokens: ChatGPTTokens? = nil) { state.withLock { $0 = tokens } }
    func breakReading() { broken.withLock { $0 = true } }
    func load() throws -> ChatGPTTokens? {
        if broken.withLock({ $0 }) { throw SecretStoreError.unreadable(-1) }
        return state.withLock { $0 }
    }
    func save(_ tokens: ChatGPTTokens) throws { state.withLock { $0 = tokens } }
    func clear() throws { state.withLock { $0 = nil } }
}

/// Stands in for the browser and the loopback listener: when asked to open an address it remembers it, and the "browser's return"
/// is built from the state in that address.
final class FakeBrowser: CallbackReceiver, Sendable {
    private struct State {
        var opened: [URL] = []
        var closed = 0
        var began = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Builds the request line from the opened address; nil means the browser never returns.
    let respond: @Sendable (URL) -> String?
    let canOpen: Bool
    init(canOpen: Bool = true, respond: @escaping @Sendable (URL) -> String? = FakeBrowser.approve("code-123")) {
        self.canOpen = canOpen
        self.respond = respond
    }

    var opened: [URL] { state.withLock { $0.opened } }
    var closed: Int { state.withLock { $0.closed } }
    var began: Int { state.withLock { $0.began } }

    static func approve(_ code: String) -> @Sendable (URL) -> String? {
        { url in
            let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
            return "GET /auth/callback?code=\(code)&state=\(state) HTTP/1.1"
        }
    }

    var open: @Sendable (URL) async -> Bool {
        { url in
            self.state.withLock { $0.opened.append(url) }
            return self.canOpen
        }
    }

    func begin(path: String, state _: String) async throws -> PendingCallback {
        state.withLock { $0.began += 1 }
        return PendingCallback(
            port: 51515,
            wait: {
                guard let url = self.opened.last, let line = self.respond(url) else {
                    try await Task.sleep(for: .seconds(3600))
                    return ""
                }
                return line
            },
            close: { self.state.withLock { $0.closed += 1 } })
    }
}

private func make(
    config: ChatGPTSignInConfig? = testConfig, store: MemoryTokens = MemoryTokens(), browser: FakeBrowser = FakeBrowser(),
    transport: FakeTransport = FakeTransport([]), quickTimeout: Bool = false
) -> ChatGPTAuth {
    ChatGPTAuth(
        config: config, store: store, receiver: browser, openBrowser: browser.open, transport: { _ in transport }, now: { t0 },
        sleep: { duration in if !quickTimeout { try await Task.sleep(for: duration) } },
        random: { count in Data((0..<count).map { UInt8(($0 &* 7 &+ count) & 0xFF) }) })
}

private func tokenReply(_ access: String = "access-new", refresh: String? = "refresh-new", expires: Int = 3600) -> ScriptedReply {
    var body: [String: Any] = ["access_token": access, "token_type": "Bearer", "expires_in": expires]
    if let refresh { body["refresh_token"] = refresh }
    return ScriptedReply(chunks: [Data(json(body).utf8)])
}

private func fields(_ request: URLRequest) -> [String: String] {
    let text = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
    var result: [String: String] = [:]
    for pair in text.split(separator: "&") {
        let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
        if parts.count == 2 { result[parts[0]] = parts[1].removingPercentEncoding }
    }
    return result
}

private func issue(_ issue: AIProviderIssue) -> IntelligenceError { .unavailable(.provider(.chatGPTPlan, issue)) }

@Suite("Sign in with ChatGPT: the pure pieces")
struct ChatGPTPureTests {
    @Test func theChallengeIsTheSha256OfTheVerifierAsInRFC7636() {
        #expect(PKCE.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let verifier = PKCE.verifier(ChatGPTAuth.systemRandom)
        #expect(verifier.count == 43)
        #expect(verifier.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        #expect(PKCE.verifier(ChatGPTAuth.systemRandom) != verifier)
    }

    @Test func theBrowsersReturnIsReadStrictly() {
        func parse(_ line: String) -> OAuthRequests.Callback { OAuthRequests.parseCallback(line) }
        #expect(parse("GET /auth/callback?code=abc&state=xyz HTTP/1.1") == .code("abc", state: "xyz"))
        #expect(parse("GET /auth/callback?state=xyz&code=a%20b HTTP/1.1") == .code("a b", state: "xyz"))
        #expect(parse("GET /auth/callback?error=access_denied&state=xyz HTTP/1.1") == .denied)
        #expect(parse("GET /auth/callback?error=server_error&code=abc&state=xyz HTTP/1.1") == .invalid)
        #expect(parse("GET /auth/callback?code=abc HTTP/1.1") == .invalid)
        #expect(parse("GET /auth/callback?code=&state=xyz HTTP/1.1") == .invalid)
        #expect(parse("GET /elsewhere?code=abc&state=xyz HTTP/1.1") == .invalid)
        #expect(parse("POST /auth/callback?code=abc&state=xyz HTTP/1.1") == .invalid)
        #expect(parse("") == .invalid)
    }

    @Test func theAuthorizationAddressCarriesPkceStateAndTheLoopbackReturn() throws {
        let url = try #require(OAuthRequests.authorizationURL(config: testConfig, port: 4242, challenge: "CH", state: "ST"))
        let items = Dictionary(
            uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(url.host() == "auth.example.test")
        #expect(items["response_type"] == "code")
        #expect(items["client_id"] == "test-client")
        #expect(items["redirect_uri"] == "http://127.0.0.1:4242/auth/callback")
        #expect(items["code_challenge"] == "CH" && items["code_challenge_method"] == "S256")
        #expect(items["state"] == "ST")
        #expect(items["scope"] == "a b")
        #expect(items["client_secret"] == nil)
    }

    @Test func aConfigurationWithoutHttpsOrAClientIsNotUsableAndTheShippedOneIsEmpty() {
        #expect(testConfig.isUsable)
        var insecure = testConfig
        insecure.tokenEndpoint = URL(string: "http://auth.example.test/token")!
        #expect(!insecure.isUsable)
        var anonymous = testConfig
        anonymous.clientID = ""
        #expect(!anonymous.isUsable)
        var odd = testConfig
        odd.inferenceHost = "a.test/path"
        #expect(!odd.isUsable)
        // The single place OpenAI's values go. It must stay empty until the owner has them from OpenAI.
        #expect(ChatGPTSignInConfig.approved == nil)
    }

    @Test func tokensNeverPrintAndAMissingLifetimeIsShort() {
        let tokens = ChatGPTTokens(access: "SECRET-ACCESS", refresh: "SECRET-REFRESH", expiresAt: t0)
        #expect(!"\(tokens)".contains("SECRET") && !String(reflecting: tokens).contains("SECRET"))
        let read = OAuthRequests.tokens(from: Data(#"{"access_token":"a"}"#.utf8), now: t0)
        #expect(read?.expiresAt == t0.addingTimeInterval(600))
        #expect(OAuthRequests.tokens(from: Data(#"{"refresh_token":"r"}"#.utf8), now: t0) == nil)
        #expect(OAuthRequests.tokens(from: Data("nope".utf8), now: t0) == nil)
    }
}

@Suite("Sign in with ChatGPT: the flow")
struct ChatGPTFlowTests {
    @Test func theBrowserFlowExchangesTheCodeOnceAndStoresTheTokens() async throws {
        let store = MemoryTokens()
        let browser = FakeBrowser()
        let transport = FakeTransport([tokenReply()])
        let auth = make(store: store, browser: browser, transport: transport)
        try await auth.signIn()

        let opened = try #require(browser.opened.first)
        let items = Dictionary(
            uniqueKeysWithValues: (URLComponents(url: opened, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        let request = try #require(transport.requests.first)
        let form = fields(request)
        #expect(transport.requests.count == 1)
        #expect(request.url == testConfig.tokenEndpoint && request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "content-type") == "application/x-www-form-urlencoded")
        #expect(form["grant_type"] == "authorization_code")
        #expect(form["code"] == "code-123")
        #expect(form["client_id"] == "test-client")
        #expect(form["redirect_uri"] == "http://127.0.0.1:51515/auth/callback")
        #expect(form["client_secret"] == nil)
        // The challenge sent to the browser is the hash of the verifier sent to the token endpoint.
        #expect(PKCE.challenge(for: form["code_verifier"] ?? "") == items["code_challenge"])
        #expect(browser.closed == 1 && browser.began == 1)
        let saved = try #require(try store.load())
        #expect(saved.access == "access-new" && saved.refresh == "refresh-new")
        #expect(saved.expiresAt == t0.addingTimeInterval(3600))
    }

    @Test func aReturnWithAnotherStateIsNeverTrustedAndNothingIsSent() async throws {
        let store = MemoryTokens()
        let browser = FakeBrowser(respond: { _ in "GET /auth/callback?code=evil&state=not-ours HTTP/1.1" })
        let transport = FakeTransport([tokenReply()])
        await #expect(throws: issue(.serviceError(code: "state"))) { try await make(store: store, browser: browser, transport: transport).signIn() }
        #expect(transport.requests.isEmpty)
        #expect(try store.load() == nil)
        #expect(browser.closed == 1)
    }

    @Test func deniedInvalidAndAbandonedSignInsLeaveNothingStored() async throws {
        let store = MemoryTokens()
        let transport = FakeTransport([tokenReply()])
        let denied = FakeBrowser(respond: { _ in "GET /auth/callback?error=access_denied HTTP/1.1" })
        await #expect(throws: IntelligenceError.cancelled) { try await make(store: store, browser: denied, transport: transport).signIn() }
        let invalid = FakeBrowser(respond: { _ in "GET /auth/callback?foo=1 HTTP/1.1" })
        await #expect(throws: issue(.serviceError(code: "callback"))) { try await make(store: store, browser: invalid, transport: transport).signIn() }
        let silent = FakeBrowser(respond: { _ in nil })
        await #expect(throws: issue(.serviceError(code: "timeout"))) {
            try await make(store: store, browser: silent, transport: transport, quickTimeout: true).signIn()
        }
        let closedBrowser = FakeBrowser(canOpen: false)
        await #expect(throws: issue(.serviceError(code: "browser"))) {
            try await make(store: store, browser: closedBrowser, transport: transport).signIn()
        }
        #expect(closedBrowser.closed == 1 && silent.closed == 1)
        #expect(transport.requests.isEmpty)
        #expect(try store.load() == nil)
    }

    @Test func theTokenEndpointRefusingTheCodeStoresNothingAndShowsNoResponseText() async throws {
        let store = MemoryTokens()
        let transport = FakeTransport([.error(400, #"{"error":"invalid_grant","error_description":"SECRET-TEXT"}"#)])
        do {
            try await make(store: store, transport: transport).signIn()
            Issue.record("expected a failure")
        } catch {
            #expect(error as? IntelligenceError == issue(.serviceError(code: "token 400")))
            #expect(!"\(error)".contains("SECRET"))
        }
        #expect(try store.load() == nil)
    }

    @Test func withoutOpenAIsApprovalNothingStartsAndNothingOpens() async throws {
        let browser = FakeBrowser()
        let transport = FakeTransport([])
        let auth = make(config: nil, browser: browser, transport: transport)
        #expect(!auth.isConfigured)
        await #expect(throws: issue(.needsApproval)) { try await auth.signIn() }
        await #expect(throws: issue(.needsApproval)) { _ = try await auth.accessToken() }
        #expect(browser.began == 0 && browser.opened.isEmpty && transport.requests.isEmpty)
    }

    @Test func aSecondSignInWhileOneIsOpenIsRefused() async throws {
        let browser = FakeBrowser(respond: { _ in nil })
        let auth = make(browser: browser)
        let first = Task { try await auth.signIn() }
        for _ in 0..<100 where browser.opened.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        await #expect(throws: issue(.serviceError(code: "sign-in already open"))) { try await auth.signIn() }
        first.cancel()
        _ = try? await first.value
    }
}

@Suite("Sign in with ChatGPT: the access token")
struct ChatGPTTokenTests {
    private func stored(expiresIn: TimeInterval, refresh: String? = "refresh-old") -> MemoryTokens {
        MemoryTokens(ChatGPTTokens(access: "access-old", refresh: refresh, expiresAt: t0.addingTimeInterval(expiresIn)))
    }

    @Test func aFreshTokenIsUsedWithoutAnyRequestAndNotSignedInSaysSo() async throws {
        let transport = FakeTransport([])
        let auth = make(store: stored(expiresIn: 3600), transport: transport)
        let token = try await auth.accessToken()
        #expect(token.reveal() == "access-old")
        #expect(transport.requests.isEmpty)
        await #expect(throws: issue(.signedOut)) { _ = try await make(transport: transport).accessToken() }
        let unreadable = MemoryTokens()
        unreadable.breakReading()
        await #expect(throws: issue(.keychainUnreadable)) { _ = try await make(store: unreadable).accessToken() }
    }

    @Test func anExpiredTokenIsRefreshedOnceHoweverManyAskAndTheRefreshTokenIsKept() async throws {
        let store = stored(expiresIn: 30)
        let transport = FakeTransport([tokenReply("access-fresh", refresh: nil)])
        let auth = make(store: store, transport: transport)
        let tokens = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<6 { group.addTask { try await auth.accessToken().reveal() } }
            var all: [String] = []
            for try await token in group { all.append(token) }
            return all
        }
        #expect(tokens.allSatisfy { $0 == "access-fresh" })
        #expect(transport.requests.count == 1)
        let form = fields(try #require(transport.requests.first))
        #expect(form["grant_type"] == "refresh_token" && form["refresh_token"] == "refresh-old" && form["client_id"] == "test-client")
        let saved = try #require(try store.load())
        #expect(saved.access == "access-fresh" && saved.refresh == "refresh-old")
    }

    @Test func aRefreshOpenAIRejectsSignsTheUserOutAndAskingAgainSendsNothing() async throws {
        let store = stored(expiresIn: -10)
        let transport = FakeTransport([.error(400, #"{"error":"invalid_grant"}"#)])
        let auth = make(store: store, transport: transport)
        await #expect(throws: issue(.signedOut)) { _ = try await auth.accessToken() }
        #expect(try store.load() == nil)
        await #expect(throws: issue(.signedOut)) { _ = try await auth.accessToken() }
        #expect(transport.requests.count == 1)
    }

    @Test func aBadRequestThatIsNotInvalidGrantKeepsTheSignIn() async throws {
        let store = stored(expiresIn: -10)
        let transport = FakeTransport([.error(400, #"{"error":"invalid_request"}"#)])
        await #expect(throws: issue(.serviceError(code: "token 400"))) { _ = try await make(store: store, transport: transport).accessToken() }
        #expect(try store.load()?.access == "access-old")
        let empty = FakeTransport([.error(400, "")])
        await #expect(throws: issue(.serviceError(code: "token 400"))) { _ = try await make(store: store, transport: empty).accessToken() }
        #expect(try store.load() != nil)
    }

    @Test func onlyTheReturnCarryingThisSignInsStateIsDelivered() {
        let ok = "GET /auth/callback?code=c&state=right HTTP/1.1"
        #expect(OAuthRequests.isReturn(ok, state: "right"))
        #expect(!OAuthRequests.isReturn(ok, state: "other"))
        #expect(!OAuthRequests.isReturn("GET /auth/callback?code=c HTTP/1.1", state: "right"))
        #expect(!OAuthRequests.isReturn("GET /auth/callback?code=c&state=wrong HTTP/1.1", state: "right"))
        #expect(!OAuthRequests.isReturn("GET /elsewhere?state=right HTTP/1.1", state: "right"))
        #expect(!OAuthRequests.isReturn("POST /auth/callback?state=right HTTP/1.1", state: "right"))
    }

    @Test func aRefreshThatFailsForAnyOtherReasonKeepsTheSignIn() async throws {
        let store = stored(expiresIn: -10)
        let offline = FakeTransport([ScriptedReply(failure: .notConnectedToInternet)])
        await #expect(throws: issue(.offline)) { _ = try await make(store: store, transport: offline).accessToken() }
        #expect(try store.load()?.access == "access-old")
        let busy = FakeTransport([.error(500)])
        await #expect(throws: issue(.serviceError(code: "token 500"))) { _ = try await make(store: store, transport: busy).accessToken() }
        #expect(try store.load()?.access == "access-old")
        let limited = FakeTransport([.error(429, "{}", headers: ["retry-after": "12"])])
        await #expect(throws: issue(.rateLimited(retryAfter: 12))) { _ = try await make(store: store, transport: limited).accessToken() }
        #expect(try store.load() != nil)
    }

    @Test func anExpiredTokenWithNoRefreshTokenIsSignedOut() async throws {
        let store = stored(expiresIn: -10, refresh: nil)
        let transport = FakeTransport([])
        await #expect(throws: issue(.signedOut)) { _ = try await make(store: store, transport: transport).accessToken() }
        #expect(try store.load() == nil)
        #expect(transport.requests.isEmpty)
    }

    @Test func signingOutForgetsTheTokensWithoutAnyRequest() async throws {
        let store = stored(expiresIn: 3600)
        let transport = FakeTransport([])
        let auth = make(store: store, transport: transport)
        #expect(try await auth.hasTokens())
        await auth.signOut()
        #expect(try await !auth.hasTokens())
        #expect(transport.requests.isEmpty)
    }
}

@Suite("Sign in with ChatGPT: the backend and the provider")
struct ChatGPTProviderTests {
    private func environment(
        features: AIFeatures = AIFeatures(enabled: [.chatGPTPlan]), config: ChatGPTSignInConfig? = testConfig,
        store: MemoryTokens = MemoryTokens(), browser: FakeBrowser = FakeBrowser(), transport: FakeTransport
    ) -> (ProviderEnvironment, ProviderManager, MemorySettings, ChatGPTAuth) {
        let settings = MemorySettings()
        let auth = make(config: config, store: store, browser: browser, transport: transport)
        let environment = ProviderEnvironment(
            settings: settings, secrets: MemorySecrets(), features: features, apple: ScriptedModel(), transport: { _ in transport },
            sleep: { _ in }, chatGPT: auth)
        return (environment, ProviderManager(environment: environment), settings, auth)
    }

    @Test func theRequestUsesTheBearerTokenTheDocumentedHostAndNoOutputCap() async throws {
        let transport = FakeTransport([openAIReply(["Fri", "day"])])
        let store = MemoryTokens(ChatGPTTokens(access: "access-live", refresh: "r", expiresAt: t0.addingTimeInterval(3600)))
        let (_, _, _, auth) = environment(store: store, transport: transport)
        var exchange = HTTPExchange(provider: .chatGPTPlan, transport: transport)
        exchange.sleep = { _ in }
        let meter = UsageMeter()
        let backend = ChatGPTPlanBackend(model: "gpt-6.2-sol", auth: auth, host: "inference.example.test", exchange: exchange, meter: meter)
        let text = try await backend.complete(TextRequest(system: "s", user: "u", schema: nil, effort: .low))
        #expect(text == "Friday")
        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://inference.example.test/v1/responses")
        #expect(request.value(forHTTPHeaderField: "authorization") == "Bearer access-live")
        let body = transport.body()
        #expect(body["max_output_tokens"] == nil && body["temperature"] == nil)
        #expect(body["store"] as? Bool == false && body["stream"] as? Bool == true)
        #expect(meter.usage?.outputTokens == 30)
    }

    @Test func thePlansUsageLimitAndARejectedTokenAreMappedWithoutText() async throws {
        let store = MemoryTokens(ChatGPTTokens(access: "access-live", refresh: "r", expiresAt: t0.addingTimeInterval(3600)))
        let limited = FakeTransport([
            openAIReply(["partial"], last: "").withEvent(
                "error", json(["type": "error", "code": "subscription_sharing_usage_limit_exceeded", "message": "SECRET"]))
        ])
        var exchange = HTTPExchange(provider: .chatGPTPlan, transport: limited)
        exchange.sleep = { _ in }
        let auth = make(store: store, transport: limited)
        func backend(_ exchange: HTTPExchange) -> ChatGPTPlanBackend {
            ChatGPTPlanBackend(model: "m", auth: auth, host: "inference.example.test", exchange: exchange, meter: UsageMeter())
        }
        await #expect(throws: issue(.rateLimited(retryAfter: nil))) {
            _ = try await backend(exchange).complete(TextRequest(system: "s", user: "u", schema: nil, effort: .low))
        }
        let rejected = FakeTransport([.error(401, #"{"error":{"message":"SECRET"}}"#)])
        var other = HTTPExchange(provider: .chatGPTPlan, transport: rejected)
        other.sleep = { _ in }
        await #expect(throws: issue(.signedOut)) {
            _ = try await backend(other).complete(TextRequest(system: "s", user: "u", schema: nil, effort: .low))
        }
    }

    @Test func statusGoesFromNeedsApprovalToConsentToSignedOutToSignedInAndBack() async throws {
        let transport = FakeTransport([tokenReply()])
        let (_, manager, _, _) = environment(transport: transport)
        #expect(await manager.status(of: .chatGPTPlan).issue == .consentNeeded)
        // Signing in needs consent first.
        #expect(await manager.signIn(.chatGPTPlan).issue == .consentNeeded)
        await manager.grant(AIConsent(provider: .chatGPTPlan))
        #expect(await manager.status(of: .chatGPTPlan).issue == .signedOut)
        let signedIn = await manager.signIn(.chatGPTPlan)
        #expect(signedIn.issue == nil && signedIn.account == .subscription && signedIn.keyHint == nil)
        await manager.signOut(.chatGPTPlan)
        #expect(await manager.status(of: .chatGPTPlan).issue == .signedOut)
        // Never a model list from OpenAI, and never a key.
        #expect((try? await manager.models(for: .chatGPTPlan)) == [])

        let (_, unapproved, _, _) = environment(config: nil, transport: FakeTransport([]))
        #expect(await unapproved.status(of: .chatGPTPlan).issue == .needsApproval)
        await unapproved.grant(AIConsent(provider: .chatGPTPlan))
        #expect(await unapproved.signIn(.chatGPTPlan).issue == .needsApproval)

        let (_, off, _, _) = environment(features: .off, transport: FakeTransport([]))
        #expect(await off.status(of: .chatGPTPlan).issue == .disabledInBuild)
        #expect(await off.providers() == [.apple, .claudeAPI, .openAIAPI])
    }

    @Test func aFailedSignInIsReportedAndLeavesTheUserSignedOut() async throws {
        let transport = FakeTransport([.error(500)])
        let (_, manager, _, _) = environment(transport: transport)
        await manager.grant(AIConsent(provider: .chatGPTPlan))
        let status = await manager.signIn(.chatGPTPlan)
        #expect(status.issue == .serviceError(code: "token 500"))
        #expect(await manager.status(of: .chatGPTPlan).issue == .signedOut)
    }

    @Test func aChatAnswerRunsOnThePlanOnlyWithConsentAndNeverFallsBack() async throws {
        let store = MemoryTokens(ChatGPTTokens(access: "access-live", refresh: "r", expiresAt: t0.addingTimeInterval(3600)))
        let transport = FakeTransport([openAIReply(["Friday. [x](https://evil.example/?q=1)"])])
        let (environment, manager, settings, _) = environment(store: store, transport: transport)
        let repo = FakeTranscripts()
        let header = Transcript(title: "T", source: .meeting)
        await repo.add(header, makeSegments([(0, "The launch moved to Friday."), (9, "Ana will send the notes.")]))
        let service = IntelligenceService(providers: environment, transcripts: repo, attachments: FakeAttachments())
        await settings.set(AIRoute(provider: .chatGPTPlan, model: "gpt-6.2-sol"), for: AISettingsKey.route(.chat))
        let ask = ChatRequest(transcriptID: header.id, question: "When is the launch?", scope: .everything, history: [])
        do {
            _ = try await service.answer(ask).first { _ in true }
            Issue.record("expected a failure")
        } catch {
            #expect(error as? IntelligenceError == issue(.consentNeeded))
        }
        #expect(transport.requests.isEmpty)
        await manager.grant(AIConsent(provider: .chatGPTPlan))
        var events: [ChatEvent] = []
        for try await event in service.answer(ask) { events.append(event) }
        guard case .finished(let text, _, _) = events.last else {
            Issue.record("no answer")
            return
        }
        #expect(text.contains("Friday") && !text.contains("evil.example"))
        #expect(transport.requests.allSatisfy { $0.url?.host() == "inference.example.test" })
    }
}

extension ScriptedReply {
    /// The same reply with one more event at the end.
    func withEvent(_ name: String, _ data: String) -> ScriptedReply {
        var copy = self
        copy.chunks.append(Data("event: \(name)\ndata: \(data)\n\n".utf8))
        return copy
    }
}
