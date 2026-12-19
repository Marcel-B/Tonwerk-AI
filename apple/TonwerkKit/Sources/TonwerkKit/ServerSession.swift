import Foundation
import HTTPTypes
import OpenAPIRuntime
import os

/// The calls the generated client cannot make (uploads, downloads, answers it cannot decode), with the login when the
/// server asks for one: `Authorization: Bearer` and `X-CSRF: 1`, which the server wants on changing calls with a
/// token. Only requests to the server in use carry the token, never one to another host. One per app, like
/// `URLSession.shared`, which it replaces for these calls; ``use(_:credentials:)`` points it at the server.
public final class ServerSession: Sendable {
    public static let shared = ServerSession()

    private struct Target: Sendable {
        var server: URL
        var credentials: Credentials
    }

    private let target = OSAllocatedUnfairLock<Target?>(initialState: nil)
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// The server and its login; nil credentials: calls without a token.
    public func use(_ server: URL?, credentials: Credentials?) {
        let next: Target? = if let server, let credentials { Target(server: server, credentials: credentials) } else { nil }
        target.withLock { $0 = next }
    }

    /// The login for a request to `url`, when it goes to the server in use.
    public func credentials(for url: URL) -> Credentials? {
        target.withLock { target in
            guard let target, Self.sameOrigin(url, target.server) else { return nil }
            return target.credentials
        }
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await send(request) { try await self.session.data(for: $0) }
    }

    public func data(from url: URL) async throws -> (Data, URLResponse) {
        try await data(for: URLRequest(url: url))
    }

    public func upload(for request: URLRequest, from body: Data) async throws -> (Data, URLResponse) {
        try await send(request) { try await self.session.upload(for: $0, from: body) }
    }

    public func upload(for request: URLRequest, fromFile file: URL) async throws -> (Data, URLResponse) {
        try await send(request) { try await self.session.upload(for: $0, fromFile: file) }
    }

    public func download(for request: URLRequest) async throws -> (URL, URLResponse) {
        try await send(request) { try await self.session.download(for: $0) }
    }

    public func download(from url: URL) async throws -> (URL, URLResponse) {
        try await download(for: URLRequest(url: url))
    }

    /// An address the player or an image view loads by itself, so no header can go along: the token as
    /// `?access_token=` (RFC 6750 §2.3), which the server takes on every GET. Unchanged without a login.
    public func media(_ url: URL) -> URL {
        guard let token = credentials(for: url)?.currentToken else { return url }
        var url = url
        url.append(queryItems: [URLQueryItem(name: "access_token", value: token)])
        return url
    }

    public func media(_ url: URL?) -> URL? {
        url.map { media($0) }
    }

    /// Once more with a fresh token when the server turns the first away: it may have run out on the way.
    private func send<T>(_ request: URLRequest, _ perform: (URLRequest) async throws -> (T, URLResponse))
        async throws -> (T, URLResponse)
    {
        guard let url = request.url, let credentials = credentials(for: url) else { return try await perform(request) }
        let token = try await credentials.accessToken()
        let answer = try await perform(Self.authorized(request, token: token))
        guard (answer.1 as? HTTPURLResponse)?.statusCode == 401 else { return answer }
        await credentials.tokenRejected(token)
        return try await perform(Self.authorized(request, token: try await credentials.accessToken()))
    }

    static func authorized(_ request: URLRequest, token: String) -> URLRequest {
        var request = request
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("1", forHTTPHeaderField: "X-CSRF")
        return request
    }

    static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        a.scheme?.lowercased() == b.scheme?.lowercased() && a.host?.lowercased() == b.host?.lowercased()
            && (a.port ?? defaultPort(a)) == (b.port ?? defaultPort(b))
    }

    private static func defaultPort(_ url: URL) -> Int {
        url.scheme?.lowercased() == "http" ? 80 : 443
    }
}

/// The same for the generated client: every operation, the event stream too, carries the token when the server
/// asks for a login.
struct AuthorizationMiddleware: ClientMiddleware {
    let session: ServerSession

    func intercept(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        guard let credentials = session.credentials(for: baseURL) else { return try await next(request, body, baseURL) }
        let token = try await credentials.accessToken()
        let answer = try await next(Self.authorized(request, token: token), body, baseURL)
        // A body read once cannot go out again; such a call fails with the 401 and the next one is fresh.
        guard answer.0.status == .unauthorized, body == nil || body?.iterationBehavior == .multiple else { return answer }
        await credentials.tokenRejected(token)
        return try await next(Self.authorized(request, token: try await credentials.accessToken()), body, baseURL)
    }

    static func authorized(_ request: HTTPRequest, token: String) -> HTTPRequest {
        var request = request
        request.headerFields[.authorization] = "Bearer \(token)"
        request.headerFields[HTTPField.Name("X-CSRF")!] = "1"
        return request
    }
}
