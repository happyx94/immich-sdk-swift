import Foundation
import HTTPTypes
import OpenAPIRuntime
import OpenAPIURLSession

/// Another name for the generated `Client`, handy when `Client` clashes with a type in your app.
public typealias ImmichClient = Client

extension Client {
    /// Creates a client without credentials, for the few public endpoints (`pingServer`, `login`,
    /// `signUpAdmin`, ...).
    public init(
        serverURL: URL,
        transport: any ClientTransport = ImmichAPI.defaultTransport(),
        middlewares: [any ClientMiddleware] = []
    ) {
        self.init(
            serverURL: ImmichAPI.apiURL(for: serverURL),
            configuration: ImmichAPI.configuration,
            transport: transport,
            middlewares: [SecretRedactingMiddleware()] + middlewares + [RangeHeadersMiddleware()]
        )
    }

    /// Creates a client for an Immich server that authenticates with an API key.
    ///
    /// - Parameters:
    ///   - serverURL: The server's base URL, for example `https://photos.example.com`. The `/api` suffix is added
    ///     if it's missing.
    ///   - apiKey: An API key created under Account Settings > API Keys.
    ///   - transport: The HTTP transport. Defaults to `ImmichAPI.defaultTransport()`, which drops credentials on
    ///     cross-origin redirects.
    ///   - middlewares: Extra middlewares, run after the one that adds the API key. They don't see the range
    ///     headers that ``resumableDownload(id:to:source:progress:)`` adds.
    public init(
        serverURL: URL,
        apiKey: String,
        transport: any ClientTransport = ImmichAPI.defaultTransport(),
        middlewares: [any ClientMiddleware] = []
    ) {
        self.init(
            serverURL: ImmichAPI.apiURL(for: serverURL),
            configuration: ImmichAPI.configuration,
            transport: transport,
            middlewares: [SecretRedactingMiddleware(), APIKeyMiddleware(apiKey: apiKey)] + middlewares
                + [RangeHeadersMiddleware()]
        )
    }

    /// Creates a client that authenticates with a session access token, as returned by `login`.
    public init(
        serverURL: URL,
        accessToken: String,
        transport: any ClientTransport = ImmichAPI.defaultTransport(),
        middlewares: [any ClientMiddleware] = []
    ) {
        self.init(
            serverURL: ImmichAPI.apiURL(for: serverURL),
            configuration: ImmichAPI.configuration,
            transport: transport,
            middlewares: [SecretRedactingMiddleware(), BearerTokenMiddleware(token: accessToken)] + middlewares
                + [RangeHeadersMiddleware()]
        )
    }
}

/// Helpers that don't fit on `Client`.
public enum ImmichAPI {
    /// Client configuration that matches what Immich sends. Immich writes dates with milliseconds
    /// (`2026-01-02T03:04:05.000Z`), which the runtime's default transcoder rejects. Pass this if you call
    /// `Client.init(serverURL:configuration:transport:middlewares:)` yourself.
    public static let configuration = Configuration(dateTranscoder: ImmichDateTranscoder())

    /// Returns `serverURL` with `/api` appended, unless the path already ends in `/api`. Trailing slashes, the
    /// query and the fragment are dropped, since the transport appends each operation's path to this URL.
    public static func apiURL(for serverURL: URL) -> URL {
        guard var components = URLComponents(url: serverURL, resolvingAgainstBaseURL: false) else {
            return serverURL.appendingPathComponent("api")
        }
        var path = components.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        components.percentEncodedPath = path.hasSuffix("/api") ? path : path + "/api"
        components.query = nil
        components.fragment = nil
        return components.url ?? serverURL.appendingPathComponent("api")
    }
}

extension HTTPField.Name {
    /// The header Immich reads API keys from.
    public static let immichAPIKey = Self("x-api-key")!
}

/// Adds an `x-api-key` header to every request.
public struct APIKeyMiddleware: ClientMiddleware {
    private let apiKey: String

    public init(apiKey: String) {
        self.apiKey = apiKey
    }

    public func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var request = request
        request.headerFields[.immichAPIKey] = apiKey
        return try await next(request, body, baseURL)
    }
}

/// Adds an `Authorization: Bearer` header to every request.
public struct BearerTokenMiddleware: ClientMiddleware {
    private let token: String

    public init(token: String) {
        self.token = token
    }

    public func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var request = request
        request.headerFields[.authorization] = "Bearer \(token)"
        return try await next(request, body, baseURL)
    }
}

/// Reads ISO 8601 dates with or without fractional seconds and writes them with milliseconds, like Immich does.
public struct ImmichDateTranscoder: DateTranscoder {
    public init() {}

    public func encode(_ date: Date) throws -> String {
        Self.fractional.format(date)
    }

    public func decode(_ string: String) throws -> Date {
        if let date = try? Self.fractional.parse(string) { return date }
        if let date = try? Self.plain.parse(string) { return date }
        throw DecodingError.dataCorrupted(
            .init(codingPath: [], debugDescription: "Expected an ISO 8601 date, got \(string)"))
    }

    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let plain = Date.ISO8601FormatStyle()
}
