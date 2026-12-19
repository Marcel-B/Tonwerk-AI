import Foundation
import HTTPTypes
import OpenAPIRuntime
import TonwerkKit
import XCTest
import os

/// The login against a stand-in for the server and the Identity Server, answered through `URLProtocol`.
final class LoginTests: XCTestCase {
    private let server = URL(string: "https://tonwerk.test")!
    private let issuer = URL(string: "https://identity.test")!
    private var info: LoginInfo {
        LoginInfo(issuer: issuer, clientId: "tonwerk-ai-app", scopes: ["tonwerk-ai-api", "openid", "offline_access"])
    }

    override func tearDown() {
        Stub.reset()
        super.tearDown()
    }

    // MARK: Where to sign in

    func testTheServerSaysWhereToSignIn() async throws {
        Stub.answer { request in
            XCTAssertEqual(request.url?.path, "/api/login")
            return .json(["issuer": "https://identity.test", "clientId": "tonwerk-ai-app", "scopes": ["tonwerk-ai-api"]])
        }
        let info = try await LoginInfo.load(from: server, session: Stub.session)
        XCTAssertEqual(info, LoginInfo(issuer: issuer, clientId: "tonwerk-ai-app", scopes: ["tonwerk-ai-api"]))
    }

    func testA404MeansNoLoginAsWithTheCSharpServer() async throws {
        Stub.answer { _ in .status(404) }
        let info = try await LoginInfo.load(from: server, session: Stub.session)
        XCTAssertNil(info)
    }

    func testAnotherAnswerIsAnError() async {
        Stub.answer { _ in .status(502) }
        do {
            _ = try await LoginInfo.load(from: server, session: Stub.session)
            XCTFail("no error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("502"), error.localizedDescription)
        }
    }

    // MARK: OAuth

    func testTheS256ChallengeIsTheRfcs() {
        // RFC 7636, Appendix B
        XCTAssertEqual(PKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk").challenge,
                       "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    func testTheAuthorizationRequestAndTheCallback() throws {
        let client = OAuthClient(discovery: discovery, clientId: "tonwerk-ai-app", redirectURI: Credentials.redirectURI,
                                 scopes: ["tonwerk-ai-api", "openid"])
        let url = client.authorizationURL(pkce: PKCE(verifier: "v"), state: "s1")
        let items = Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            .map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["response_type"], "code")
        XCTAssertEqual(items["client_id"], "tonwerk-ai-app")
        XCTAssertEqual(items["redirect_uri"], "de.bvelop.tonwerk.ai:/oauth/callback")
        XCTAssertEqual(items["scope"], "tonwerk-ai-api openid")
        XCTAssertEqual(items["code_challenge_method"], "S256")

        XCTAssertEqual(try client.code(from: URL(string: "de.bvelop.tonwerk.ai:/oauth/callback?code=c1&state=s1")!, state: "s1"), "c1")
        XCTAssertThrowsError(try client.code(from: URL(string: "de.bvelop.tonwerk.ai:/oauth/callback?code=c1&state=x")!, state: "s1")) {
            XCTAssertEqual($0 as? OAuthError, .stateMismatch)
        }
        XCTAssertThrowsError(try client.code(
            from: URL(string: "de.bvelop.tonwerk.ai:/oauth/callback?error=access_denied&state=s1")!, state: "s1")) {
            XCTAssertEqual($0 as? OAuthError, .authorizationFailed("access_denied"))
        }
    }

    func testSigningInKeepsTheTokensAndRefreshesThemInTime() async throws {
        let identity = FakeIdentity()
        Stub.answer(identity.answer)
        let store = MemoryStore()
        let credentials = Credentials(info: info, store: store, session: Stub.session)
        let isSignedIn = await credentials.isSignedIn
        XCTAssertFalse(isSignedIn)

        try await credentials.signIn(with: FakeBrowser())

        let first = try await credentials.accessToken()
        XCTAssertEqual(first, "access-1")
        XCTAssertEqual(credentials.currentToken, "access-1")
        XCTAssertEqual(store.saved.values.first?.refreshToken, "refresh-1")
        XCTAssertEqual(identity.grants, ["authorization_code"])
        XCTAssertEqual(identity.verifierMatched, true)

        // Turned away by the server: the next call refreshes, and the rotated refresh token is kept.
        await credentials.tokenRejected(first)
        let second = try await credentials.accessToken()
        XCTAssertEqual(second, "access-2")
        XCTAssertEqual(store.saved.values.first?.refreshToken, "refresh-2")
        XCTAssertEqual(identity.grants, ["authorization_code", "refresh_token"])

        // A later start reads them from the store.
        let again = Credentials(info: info, store: store, session: Stub.session)
        let token = try await again.accessToken()
        XCTAssertEqual(token, "access-2")
    }

    func testARefreshTurnedAwayAsksForANewLogin() async throws {
        let identity = FakeIdentity()
        Stub.answer(identity.answer)
        let store = MemoryStore()
        let credentials = Credentials(info: info, store: store, session: Stub.session)
        try await credentials.signIn(with: FakeBrowser())
        identity.refuseRefresh = true
        let asked = expectation(description: "sign-in required")
        await credentials.whenSignInRequired { asked.fulfill() }

        await credentials.tokenRejected("access-1")
        do {
            _ = try await credentials.accessToken()
            XCTFail("no error")
        } catch {
            XCTAssertEqual(error as? OAuthError, .signInRequired)
        }
        await fulfillment(of: [asked], timeout: 1)
        XCTAssertTrue(store.saved.isEmpty)
        let isSignedIn = await credentials.isSignedIn
        XCTAssertFalse(isSignedIn)
    }

    // MARK: Calls with the token

    func testCallsToTheServerCarryTheTokenAndOthersDoNot() async throws {
        let identity = FakeIdentity()
        let seen = Seen()
        Stub.answer { request in
            if request.url?.host == "identity.test" { return identity.answer(request) }
            seen.add(request)
            return .status(200)
        }
        let session = try await signedInSession()

        var post = URLRequest(url: server.appending(path: "api/generate"))
        post.httpMethod = "POST"
        _ = try await session.upload(for: post, from: Data("{}".utf8))
        _ = try await session.data(from: URL(string: "https://elsewhere.test/api/generate")!)

        XCTAssertEqual(seen.requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer access-1")
        XCTAssertEqual(seen.requests[0].value(forHTTPHeaderField: "X-CSRF"), "1")
        XCTAssertNil(seen.requests[1].value(forHTTPHeaderField: "Authorization"))
    }

    func testA401IsTriedOnceMoreWithAFreshToken() async throws {
        let identity = FakeIdentity()
        let seen = Seen()
        Stub.answer { request in
            if request.url?.host == "identity.test" { return identity.answer(request) }
            seen.add(request)
            return request.value(forHTTPHeaderField: "Authorization") == "Bearer access-1" ? .status(401) : .status(200)
        }
        let session = try await signedInSession()

        let (_, response) = try await session.data(from: server.appending(path: "api/tonregal"))

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(seen.requests.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer access-1", "Bearer access-2"])
    }

    func testMediaAddressesCarryTheTokenInTheQuery() async throws {
        Stub.answer(FakeIdentity().answer)
        let plain = ServerSession(session: Stub.session)
        let stream = server.appending(path: "api/songs/run/song1/stream")
        XCTAssertEqual(plain.media(stream), stream, "without a login the address stays")

        let session = try await signedInSession()
        XCTAssertEqual(session.media(stream).absoluteString, "https://tonwerk.test/api/songs/run/song1/stream?access_token=access-1")
        let elsewhere = URL(string: "https://tonwerk.test:8443/api/songs/run/song1/stream")!
        XCTAssertEqual(session.media(elsewhere), elsewhere, "another port is another server")
    }

    func testTheGeneratedClientCarriesTheTokenToo() async throws {
        Stub.answer(FakeIdentity().answer)
        let session = try await signedInSession()
        let transport = Recording()
        let tonwerk = Tonwerk(server: server, transport: transport, login: session)

        _ = try? await tonwerk.api.getStatus()

        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.headerFields[.authorization], "Bearer access-1")
        XCTAssertEqual(request.headerFields[HTTPField.Name("X-CSRF")!], "1")
    }

    func testWithoutALoginTheGeneratedClientSendsNoToken() async throws {
        let transport = Recording()
        let tonwerk = Tonwerk(server: server, transport: transport, login: ServerSession(session: Stub.session))

        _ = try? await tonwerk.api.getStatus()

        XCTAssertNil(try XCTUnwrap(transport.requests.first).headerFields[.authorization])
    }

    // MARK: Helpers

    private var discovery: OIDCDiscovery {
        OIDCDiscovery(issuer: issuer, authorizationEndpoint: issuer.appending(path: "connect/authorize"),
                      tokenEndpoint: issuer.appending(path: "connect/token"))
    }

    private func signedInSession() async throws -> ServerSession {
        let credentials = Credentials(info: info, store: MemoryStore(), session: Stub.session)
        try await credentials.signIn(with: FakeBrowser())
        let session = ServerSession(session: Stub.session)
        session.use(server, credentials: credentials)
        return session
    }
}

// MARK: Stand-ins

/// Answers what the login page would: the redirect with the code and the state it was given.
private struct FakeBrowser: WebAuthenticating {
    func authenticate(url: URL, callbackScheme: String) async throws -> URL {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let state = items.first { $0.name == "state" }?.value ?? ""
        let challenge = items.first { $0.name == "code_challenge" }?.value ?? ""
        return URL(string: "\(callbackScheme):/oauth/callback?code=\(challenge)&state=\(state)")!
    }
}

/// Discovery and the token endpoint, with numbered tokens and rotating refresh tokens.
private final class FakeIdentity: @unchecked Sendable {
    private let lock = NSLock()
    private var issued = 0
    private(set) var grants: [String] = []
    private(set) var verifierMatched: Bool?
    var refuseRefresh = false

    func answer(_ request: URLRequest) -> Stub.Answer {
        switch request.url?.path {
        case "/.well-known/openid-configuration":
            return .json([
                "issuer": "https://identity.test",
                "authorization_endpoint": "https://identity.test/connect/authorize",
                "token_endpoint": "https://identity.test/connect/token",
            ])
        case "/connect/token":
            let fields = Dictionary(uniqueKeysWithValues: String(decoding: request.bodyData, as: UTF8.self)
                .split(separator: "&").map { pair -> (String, String) in
                    let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
                    return (parts[0], parts.count > 1 ? parts[1].removingPercentEncoding ?? "" : "")
                })
            return lock.withLock {
                grants.append(fields["grant_type"] ?? "")
                if fields["grant_type"] == "authorization_code" {
                    // The browser stand-in hands the challenge back as the code.
                    verifierMatched = PKCE(verifier: fields["code_verifier"] ?? "").challenge == fields["code"]
                }
                if fields["grant_type"] == "refresh_token", refuseRefresh {
                    return .json(["error": "invalid_grant"], status: 400)
                }
                issued += 1
                return .json(["access_token": "access-\(issued)", "refresh_token": "refresh-\(issued)",
                              "expires_in": 3600, "token_type": "Bearer"])
            }
        default:
            return .status(404)
        }
    }
}

private final class MemoryStore: TokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: TokenSet] = [:]
    var saved: [String: TokenSet] { lock.withLock { entries } }
    func load(_ account: String) -> TokenSet? { lock.withLock { entries[account] } }
    func save(_ tokens: TokenSet?, for account: String) { lock.withLock { entries[account] = tokens } }
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [URLRequest] = []
    var requests: [URLRequest] { lock.withLock { list } }
    func add(_ request: URLRequest) { lock.withLock { list.append(request) } }
}

/// A transport that keeps the requests and answers 503.
private final class Recording: ClientTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var list: [HTTPRequest] = []
    var requests: [HTTPRequest] { lock.withLock { list } }

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws
        -> (HTTPResponse, HTTPBody?)
    {
        lock.withLock { list.append(request) }
        return (HTTPResponse(status: .serviceUnavailable), nil)
    }
}

/// `URLProtocol` answering from a closure, for a session of its own.
final class Stub: URLProtocol {
    struct Answer {
        var status: Int
        var body: Data
        static func status(_ status: Int) -> Answer { Answer(status: status, body: Data()) }
        static func json(_ value: Any, status: Int = 200) -> Answer {
            Answer(status: status, body: try! JSONSerialization.data(withJSONObject: value))
        }
    }

    private static let handler = OSAllocatedUnfairLock<(@Sendable (URLRequest) -> Answer)?>(initialState: nil)

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Stub.self]
        return URLSession(configuration: configuration)
    }()

    static func answer(_ handler: @escaping @Sendable (URLRequest) -> Answer) {
        self.handler.withLock { $0 = handler }
    }

    static func reset() {
        handler.withLock { $0 = nil }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let answer = Self.handler.withLock { $0 }?(request) ?? .status(500)
        let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private extension URLRequest {
    /// URLSession hands a protocol the body as a stream.
    var bodyData: Data {
        if let httpBody { return httpBody }
        guard let stream = httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
