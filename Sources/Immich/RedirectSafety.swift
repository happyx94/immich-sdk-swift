import Foundation
import OpenAPIRuntime
import OpenAPIURLSession

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

extension ImmichAPI {
    /// Headers that carry credentials. They are removed from a redirected request when the redirect leaves the
    /// origin (scheme, host and port) of the original request.
    public static let credentialHeaders: [String] = ["Authorization", "Proxy-Authorization", "x-api-key", "Cookie"]

    /// A `URLSession` whose delegate drops credential headers on cross-origin redirects. The client initializers
    /// use it by default. It has no local cache, so every call reaches the server and a conditional request gets the
    /// server's own `304`. It doesn't store or send cookies either, so the session cookie from `login` can't make a
    /// client without credentials, or any other client in the process, act as that user.
    public static let redirectSafeSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return URLSession(
            configuration: configuration, delegate: CredentialStrippingRedirectDelegate(), delegateQueue: nil)
    }()

    /// The transport the client initializers use by default: a `URLSessionTransport` backed by
    /// `redirectSafeSession`.
    public static func defaultTransport() -> URLSessionTransport {
        URLSessionTransport(configuration: .init(session: redirectSafeSession))
    }

    /// Returns `request` with credential headers removed if `request.url` is on a different origin than
    /// `original`. Header names match case-insensitively. An upgrade from `http` to `https` on the same host
    /// (default ports) keeps the headers, since they already went out on the first request. Anything that can't be
    /// parsed is treated as a different origin.
    public static func redirectedRequest(_ request: URLRequest, from original: URL?) -> URLRequest {
        guard let original, let target = request.url, Origin.keepsCredentials(from: Origin(original), to: Origin(target))
        else {
            var stripped = request
            let sensitive = Set(credentialHeaders.map { $0.lowercased() })
            for name in (request.allHTTPHeaderFields ?? [:]).keys where sensitive.contains(name.lowercased()) {
                stripped.setValue(nil, forHTTPHeaderField: name)
            }
            return stripped
        }
        return request
    }

    /// The redirect target from a relative `Location`, resolved against the response URL. Nil for an absolute or
    /// missing one, which the system already handles (and may upgrade to https).
    static func resolvedRedirectURL(_ response: HTTPURLResponse) -> URL? {
        guard let location = response.value(forHTTPHeaderField: "Location"), !location.isEmpty, let base = response.url,
            let reference = URL(string: location), reference.scheme == nil
        else { return nil }
        return URL(string: location, relativeTo: base)?.absoluteURL
    }

    static func isSameOrigin(_ original: URL?, _ target: URL) -> Bool {
        guard let original else { return false }
        return Origin.keepsCredentials(from: Origin(original), to: Origin(target))
    }

    struct Origin: Equatable {
        var scheme: String?
        var host: String?
        var port: Int?

        init(_ url: URL) {
            let components = URLComponents(url: url, resolvingAgainstBaseURL: true)
            scheme = components?.scheme?.lowercased()
            host = components?.host.flatMap { $0.isEmpty ? nil : $0.lowercased() }
            port = components?.port ?? Origin.defaultPort(for: scheme)
        }

        static func keepsCredentials(from source: Origin, to target: Origin) -> Bool {
            guard source.scheme != nil, source.host != nil, target.scheme != nil, target.host != nil else { return false }
            if source == target { return true }
            return source.scheme == "http" && source.port == 80 && target.scheme == "https" && target.port == 443
                && source.host == target.host
        }

        static func defaultPort(for scheme: String?) -> Int? {
            switch scheme {
            case "http": return 80
            case "https": return 443
            default: return nil
            }
        }
    }
}

/// A `URLSession` delegate that follows redirects but drops `Authorization`, `Proxy-Authorization`, `x-api-key`
/// and `Cookie` when the redirect goes to a different origin than the original request, so an API key or token
/// is never sent to another host. Only those headers are removed; credentials a custom middleware puts in other
/// headers are not.
///
/// On Apple platforms it also feeds upload progress from the bytes the system has sent (see
/// ``Client/uploadAsset(fileURL:isFavorite:sendChecksum:progress:)``). That needs a serial delegate queue, which is
/// what `delegateQueue: nil` gives.
///
/// Use it when you build your own session for `URLSessionTransport`:
///
/// ```swift
/// let session = URLSession(configuration: .default, delegate: CredentialStrippingRedirectDelegate(), delegateQueue: nil)
/// let client = Client(serverURL: url, apiKey: key, transport: URLSessionTransport(configuration: .init(session: session)))
/// ```
public final class CredentialStrippingRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    public override init() {}

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        var target = request
        if let fixed = ImmichAPI.resolvedRedirectURL(response), fixed != request.url {
            // URLSession on Linux and Android resolves a relative Location against the server root, so Immich's
            // "original?..." redirect from a full-size thumbnail went to /original. Follow the Location as RFC 3986
            // says instead.
            target.url = fixed
        }
        var next = ImmichAPI.redirectedRequest(target, from: task.originalRequest?.url ?? response.url)
        // Apple's URLSession drops Authorization on every redirect, even to the same origin. Put back credential
        // headers from the request being redirected (never from an earlier hop) when the origin is unchanged, so
        // both platforms behave the same.
        if next.url.map({ ImmichAPI.isSameOrigin(task.originalRequest?.url, $0) }) == true,
            let previous = task.currentRequest
        {
            for name in ImmichAPI.credentialHeaders where next.value(forHTTPHeaderField: name) == nil {
                if let value = previous.value(forHTTPHeaderField: name) { next.setValue(value, forHTTPHeaderField: name) }
            }
        }
        completionHandler(next)
    }

    #if canImport(Darwin)
        // urlSession(_:didCreateTask:) needs macOS 13, iOS 16, tvOS 16 and watchOS 9, the package minimums. Lowering
        // them means adding @available here.

        /// Links a new upload task to a waiting `uploadAsset(fileURL:progress:)` call, so its progress can follow the
        /// network.
        public func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            WireProgressRegistry.shared.taskCreated(task)
        }

        /// Passes bytes sent on to the linked upload's progress, if any.
        public func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didSendBodyData bytesSent: Int64,
            totalBytesSent: Int64,
            totalBytesExpectedToSend: Int64
        ) {
            WireProgressRegistry.shared.bytesSent(task, total: totalBytesSent)
        }
    #endif
}
