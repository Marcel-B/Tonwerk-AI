import Foundation
import Security
import os

/// Where the apps sign in, as the server's open `GET /api/login` says (the Rust server; ADR-0007). Nil from
/// ``load(from:session:)`` means no login: the C# server knows no such path, and the Rust server answers 404 while
/// the apps' client is not set up. The apps then call without a token, as they always did.
public struct LoginInfo: Codable, Sendable, Equatable {
    public var issuer: URL
    public var clientId: String
    public var scopes: [String]

    public init(issuer: URL, clientId: String, scopes: [String]) {
        self.issuer = issuer
        self.clientId = clientId
        self.scopes = scopes
    }

    public static func load(from server: URL, session: URLSession = .shared) async throws -> LoginInfo? {
        let (data, response) = try await session.data(from: server.appending(path: "api/login"))
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return try JSONDecoder().decode(LoginInfo.self, from: data)
        case 404: return nil
        case let status: throw LoginInfoError(status: status ?? 0)
        }
    }
}

struct LoginInfoError: LocalizedError {
    let status: Int
    var errorDescription: String? { String(localized: "Der Server sagt nicht, wo man sich anmeldet (\(status)).") }
}

/// The browser sheet the login page runs in; `ASWebAuthenticationSession` in the app, a stand-in in tests.
public protocol WebAuthenticating: Sendable {
    /// Opens `url` and answers the redirect to `callbackScheme` the Identity Server sends back.
    func authenticate(url: URL, callbackScheme: String) async throws -> URL
}

/// Where the tokens are kept between starts.
public protocol TokenStore: Sendable {
    func load(_ account: String) -> TokenSet?
    func save(_ tokens: TokenSet?, for account: String)
}

/// The keychain, readable only on this device and only once it was unlocked after a restart.
public struct KeychainTokenStore: TokenStore {
    private let service: String

    public init(service: String = "de.bvelop.tonwerk.ai.login") {
        self.service = service
    }

    public func load(_ account: String) -> TokenSet? {
        var query = base(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(TokenSet.self, from: data)
    }

    public func save(_ tokens: TokenSet?, for account: String) {
        SecItemDelete(base(account) as CFDictionary)
        guard let tokens, let data = try? JSONEncoder().encode(tokens) else { return }
        var item = base(account)
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }

    private func base(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }
}

/// The login at one server's Identity Server: the tokens, a fresh access token for each call, and the refresh before
/// the old one runs out. The Identity Server rotates refresh tokens, so only one refresh runs at a time.
public actor Credentials {
    /// The redirect the apps' client at the Identity Server is registered with (`auth.appClientId` on the server).
    public static let redirectURI = URL(string: "de.bvelop.tonwerk.ai:/oauth/callback")!
    public static let callbackScheme = "de.bvelop.tonwerk.ai"

    public nonisolated let info: LoginInfo
    private let store: any TokenStore
    private let session: URLSession
    private var client: OAuthClient?
    private var tokens: TokenSet?
    private var refreshing: Task<TokenSet, any Error>?
    private var onSignInRequired: (@Sendable () async -> Void)?
    /// The access token as last known, for addresses AVPlayer and AsyncImage load themselves (``ServerSession/media(_:)``),
    /// which cannot wait for a refresh.
    private nonisolated let latest: OSAllocatedUnfairLock<TokenSet?>

    public init(info: LoginInfo, store: any TokenStore = KeychainTokenStore(), session: URLSession = .shared) {
        self.info = info
        self.store = store
        self.session = session
        let saved = store.load(Self.account(info))
        tokens = saved
        latest = OSAllocatedUnfairLock(initialState: saved)
    }

    /// One entry per Identity Server and client, so a server moving to another one does not reuse a stranger's tokens.
    static func account(_ info: LoginInfo) -> String { "\(info.issuer.absoluteString) \(info.clientId)" }

    /// Read without waiting, so a start shows the right page at once.
    public nonisolated var isSignedIn: Bool {
        latest.withLock { tokens in tokens?.refreshToken != nil || tokens.map { !$0.needsRefresh() } == true }
    }

    /// Who is signed in, from the ID token: for the settings only.
    public nonisolated var userName: String? {
        let claims = latest.withLock { $0 }?.idTokenClaims ?? [:]
        return (claims["name"] ?? claims["preferred_username"] ?? claims["email"]) as? String
    }

    /// Called once a refresh is turned away for good, so the app can ask for a new login.
    public func whenSignInRequired(_ handler: @escaping @Sendable () async -> Void) {
        onSignInRequired = handler
    }

    public func signIn(with authenticator: any WebAuthenticating) async throws {
        let client = try await oauthClient()
        let pkce = PKCE.random()
        let state = randomState()
        let callback = try await authenticator.authenticate(
            url: client.authorizationURL(pkce: pkce, state: state), callbackScheme: Self.callbackScheme)
        let code = try client.code(from: callback, state: state)
        store(try await client.exchange(code: code, pkce: pkce))
    }

    public func signOut() {
        refreshing?.cancel()
        refreshing = nil
        store(nil)
    }

    public func accessToken() async throws -> String {
        guard let current = tokens else { throw OAuthError.signInRequired }
        if !current.needsRefresh() { return current.accessToken }
        return try await refresh().accessToken
    }

    /// The server turned the token away (401): the next call brings a fresh one.
    public func tokenRejected(_ token: String) {
        if tokens?.accessToken == token { tokens?.expiresAt = .distantPast }
    }

    /// The access token without waiting, for an address the player loads by itself.
    public nonisolated var currentToken: String? { latest.withLock { $0?.accessToken } }

    /// Refreshes a few minutes before the token runs out, for as long as the task runs, so ``currentToken`` stays
    /// good for the player. `Task.sleep` counts the time the device slept, so a wake-up refreshes at once.
    public func keepFresh(margin: TimeInterval = 300) async {
        while !Task.isCancelled {
            guard let current = tokens, current.refreshToken != nil else { return }
            let wait = current.expiresAt.timeIntervalSinceNow - margin
            if wait > 0 {
                try? await Task.sleep(for: .seconds(wait))
                continue
            }
            do {
                _ = try await refresh()
            } catch OAuthError.signInRequired {
                return
            } catch {
                // Identity Server out of reach: try again shortly, the token may still be good for minutes.
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    private func refresh() async throws -> TokenSet {
        if let refreshing { return try await refreshing.value }
        guard let current = tokens else { throw OAuthError.signInRequired }
        let client = try await oauthClient()
        let task = Task { try await client.refresh(current) }
        refreshing = task
        defer { refreshing = nil }
        do {
            let fresh = try await task.value
            store(fresh)
            return fresh
        } catch OAuthError.signInRequired {
            store(nil)
            await onSignInRequired?()
            throw OAuthError.signInRequired
        }
    }

    /// Discovery only when it is needed: a valid token works while the Identity Server is out of reach.
    private func oauthClient() async throws -> OAuthClient {
        if let client { return client }
        let discovery = try await OIDCDiscovery.load(issuer: info.issuer, session: session)
        let client = OAuthClient(
            discovery: discovery, clientId: info.clientId, redirectURI: Self.redirectURI, scopes: info.scopes,
            session: session)
        self.client = client
        return client
    }

    private func store(_ tokens: TokenSet?) {
        self.tokens = tokens
        latest.withLock { $0 = tokens }
        store.save(tokens, for: Self.account(info))
    }
}
