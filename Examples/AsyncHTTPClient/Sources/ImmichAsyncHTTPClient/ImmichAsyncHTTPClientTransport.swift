import AsyncHTTPClient
import Foundation
import HTTPTypes
import Immich
import NIOCore
import NIOHTTP1
import OpenAPIRuntime

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A `ClientTransport` on AsyncHTTPClient that streams both ways, for Linux and Android where `URLSessionTransport`
/// buffers whole requests and responses.
///
/// With it, on every platform:
///
/// - Download progress follows the network, and ``Immich/Client/resumableDownload(id:to:source:progress:)`` keeps
///   what arrived before a dropped connection, so the next call can resume.
/// - Upload bodies are read only as fast as the connection takes them, so upload progress follows the bytes sent.
///   It runs ahead of what the server has read by the socket buffers, which the kernel sizes (often a few MiB on a
///   fast link).
/// - Redirects are followed here rather than by AsyncHTTPClient, with the same rules as
///   `ImmichAPI.defaultTransport()`: `Authorization`, `Proxy-Authorization`, `x-api-key` and `Cookie` are dropped when
///   a redirect leaves the original origin. AsyncHTTPClient on its own keeps `x-api-key`.
///
/// ```swift
/// let client = Client(serverURL: url, apiKey: key, transport: ImmichAsyncHTTPClientTransport())
/// ```
public struct ImmichAsyncHTTPClientTransport: ClientTransport {
    /// The client requests go through. Its redirect setting must be `.disallow`, or AsyncHTTPClient follows redirects
    /// itself and forwards `x-api-key` to other hosts.
    public let client: HTTPClient
    /// How many redirects to follow for one request before failing.
    public var maxRedirects: Int
    /// A limit on getting the response headers, counted from the start of the request and across redirects, or nil
    /// for none. It doesn't cover streaming the response body: a stalled body is caught by the client's read timeout.
    public var timeout: TimeAmount?

    /// - Parameters:
    ///   - client: Defaults to ``shared``. If you pass your own, build its configuration with
    ///     ``configuration(connectTimeout:readTimeout:)`` or set `redirectConfiguration` to `.disallow`.
    ///   - maxRedirects: Defaults to 5.
    ///   - timeout: Defaults to nil, no limit on getting the response headers.
    public init(
        client: HTTPClient = ImmichAsyncHTTPClientTransport.shared, maxRedirects: Int = 5, timeout: TimeAmount? = nil
    ) {
        self.client = client
        self.maxRedirects = maxRedirects
        self.timeout = timeout
    }

    /// A client built with ``configuration(connectTimeout:readTimeout:)``, kept for the life of the process. Don't shut
    /// it down: every transport created with the default client uses it.
    public static let shared = HTTPClient(
        eventLoopGroup: HTTPClient.defaultEventLoopGroup, configuration: configuration())

    /// A configuration for clients used with this transport: redirects off (the transport follows them), no
    /// decompression, a 10 second connect timeout and a 60 second read timeout by default.
    public static func configuration(
        connectTimeout: TimeAmount = .seconds(10), readTimeout: TimeAmount = .seconds(60)
    ) -> HTTPClient.Configuration {
        var configuration = HTTPClient.Configuration()
        configuration.redirectConfiguration = .disallow
        configuration.timeout = .init(connect: connectTimeout, read: readTimeout)
        configuration.decompression = .disabled
        return configuration
    }

    public func send(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let original = try Self.requestURL(for: request, baseURL: baseURL)
        var url = original
        var method = request.method
        var fields = request.headerFields
        var body = body
        var redirects = 0
        let deadline = timeout.map { NIODeadline.now() + $0 } ?? .distantFuture

        while true {
            let response = try await execute(method: method, url: url, fields: fields, body: body, deadline: deadline)
            let location = response.headers.first(name: "Location")
            guard let next = Self.redirectTarget(status: response.status.code, location: location, from: url) else {
                return Self.convert(response, method: method)
            }
            var hop = Hop(method: method, fields: fields, hasBody: body != nil)
            hop.redirect(status: response.status.code)
            // A body that can be read only once can't be sent again. Hand the redirect back instead of losing it.
            if hop.keepsBody, let current = body, current.iterationBehavior == .single {
                return Self.convert(response, method: method)
            }
            guard redirects < maxRedirects else {
                await Self.discard(response)
                throw TooManyRedirectsError(url: original, limit: maxRedirects)
            }
            await Self.discard(response)
            try Task.checkCancellation()
            redirects += 1
            method = hop.method
            fields = Self.redirectedFields(hop.fields, to: next, from: original)
            if !hop.keepsBody { body = nil }
            url = next
        }
    }

    private func execute(
        method: HTTPRequest.Method, url: URL, fields: HTTPFields, body: HTTPBody?, deadline: NIODeadline
    ) async throws -> HTTPClientResponse {
        var request = HTTPClientRequest(url: url.absoluteString)
        request.method = HTTPMethod(rawValue: method.rawValue)
        // The client doesn't decompress, so ask for the plain body rather than let a middleware ask for gzip.
        for field in fields where field.name != .acceptEncoding {
            request.headers.add(name: field.name.rawName, value: field.value)
        }
        if let body {
            let length: HTTPClientRequest.Body.Length
            switch body.length {
            case .known(let count): length = .known(count)
            case .unknown: length = .unknown
            }
            request.body = .stream(body.map { ByteBuffer(bytes: $0) }, length: length)
        }
        return try await client.execute(request, deadline: deadline)
    }

    /// Joins the base URL (for example `https://photos.example.com/api`) and the request's path and query.
    static func requestURL(for request: HTTPRequest, baseURL: URL) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true),
            let path = request.path, let requestComponents = URLComponents(string: path)
        else { throw InvalidRequestURLError(path: request.path, baseURL: baseURL) }
        var basePath = components.percentEncodedPath
        while basePath.hasSuffix("/") { basePath.removeLast() }
        components.percentEncodedPath = basePath + requestComponents.percentEncodedPath
        components.percentEncodedQuery = requestComponents.percentEncodedQuery
        components.fragment = nil
        guard let url = components.url else { throw InvalidRequestURLError(path: request.path, baseURL: baseURL) }
        return url
    }

    /// Where a redirect response points, or nil if it isn't one this transport follows: 301, 302, 303, 307 or 308
    /// with a `Location` that resolves to an http or https URL.
    static func redirectTarget(status: UInt, location: String?, from url: URL) -> URL? {
        guard [301, 302, 303, 307, 308].contains(status), let location, !location.isEmpty,
            let target = URL(string: location, relativeTo: url)?.absoluteURL,
            let scheme = target.scheme?.lowercased(), scheme == "http" || scheme == "https", target.host != nil
        else { return nil }
        return target
    }

    /// `fields` with credential headers and `Origin` removed if `target` is on another origin than `original`, using
    /// the same check as `ImmichAPI.redirectedRequest(_:from:)`.
    static func redirectedFields(_ fields: HTTPFields, to target: URL, from original: URL) -> HTTPFields {
        let name = ImmichAPI.credentialHeaders[0]
        var probe = URLRequest(url: target)
        probe.setValue("probe", forHTTPHeaderField: name)
        guard ImmichAPI.redirectedRequest(probe, from: original).value(forHTTPHeaderField: name) == nil else {
            return fields
        }
        var result = fields
        for name in ImmichAPI.credentialHeaders {
            result[HTTPField.Name(name)!] = nil
        }
        result[.origin] = nil
        return result
    }

    static func convert(_ response: HTTPClientResponse, method: HTTPRequest.Method) -> (HTTPResponse, HTTPBody?) {
        var fields = HTTPFields()
        for header in response.headers {
            guard let name = HTTPField.Name(header.name) else { continue }
            fields.append(HTTPField(name: name, value: header.value))
        }
        let length: HTTPBody.Length
        if let value = fields[.contentLength], let count = Int64(value), count >= 0 {
            length = .known(count)
        } else {
            length = .unknown
        }
        let status = HTTPResponse.Status(code: Int(response.status.code), reasonPhrase: response.status.reasonPhrase)
        let code = response.status.code
        let body: HTTPBody?
        switch method {
        case _ where code < 200 || code == 204 || code == 304:
            body = nil
        case .head, .connect, .trace:
            body = nil
        default:
            body = HTTPBody(
                response.body.map { ArraySlice($0.readableBytesView) }, length: length, iterationBehavior: .single)
        }
        return (HTTPResponse(status: status, headerFields: fields), body)
    }

    /// Reads and drops a redirect's body, so the connection can be reused. Big or broken bodies just close it.
    private static func discard(_ response: HTTPClientResponse) async {
        _ = try? await response.body.collect(upTo: 64 * 1024)
    }
}

/// The method, headers and body rules for following one redirect.
struct Hop {
    var method: HTTPRequest.Method
    var fields: HTTPFields
    /// Whether the next request sends the body again.
    private(set) var keepsBody: Bool

    init(method: HTTPRequest.Method, fields: HTTPFields, hasBody: Bool) {
        self.method = method
        self.fields = fields
        keepsBody = hasBody
    }

    /// 303 turns anything but HEAD into a GET, and so do 301 and 302 for POST, like browsers and URLSession.
    /// 307 and 308 keep the method and body.
    mutating func redirect(status: UInt) {
        let toGet: Bool
        switch status {
        case 303: toGet = method != .head
        case 301, 302: toGet = method == .post
        default: toGet = false
        }
        guard toGet else { return }
        method = .get
        keepsBody = false
        fields[.contentLength] = nil
        fields[.contentType] = nil
        fields[.transferEncoding] = nil
    }
}

/// Thrown when a request is redirected more times than ``ImmichAsyncHTTPClientTransport/maxRedirects``.
public struct TooManyRedirectsError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The URL the request started at.
    public var url: URL
    /// The limit that was hit.
    public var limit: Int

    public var description: String { "More than \(limit) redirects starting at \(url.absoluteString)" }
}

/// Thrown when the base URL and the request's path don't make a valid URL.
public struct InvalidRequestURLError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The request's path.
    public var path: String?
    /// The client's base URL.
    public var baseURL: URL

    public var description: String { "Can't build a URL from \(path ?? "<no path>") and \(baseURL.absoluteString)" }
}
