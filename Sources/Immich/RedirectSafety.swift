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
    /// use it by default.
    public static let redirectSafeSession: URLSession = URLSession(
        configuration: .default, delegate: CredentialStrippingRedirectDelegate(), delegateQueue: nil)

    /// The transport the client initializers use by default: a `URLSessionTransport` backed by
    /// `redirectSafeSession`.
    public static func defaultTransport() -> URLSessionTransport {
        URLSessionTransport(configuration: .init(session: redirectSafeSession))
    }

    /// Returns `request` with credential headers removed if `request.url` is on a different origin than
    /// `original`. Header names match case-insensitively.
    public static func redirectedRequest(_ request: URLRequest, from original: URL?) -> URLRequest {
        guard let original, let target = request.url, Origin(original) == Origin(target) else {
            var stripped = request
            let sensitive = Set(credentialHeaders.map { $0.lowercased() })
            for name in (request.allHTTPHeaderFields ?? [:]).keys where sensitive.contains(name.lowercased()) {
                stripped.setValue(nil, forHTTPHeaderField: name)
            }
            return stripped
        }
        return request
    }

    struct Origin: Equatable {
        var scheme: String?
        var host: String?
        var port: Int?

        init(_ url: URL) {
            let components = URLComponents(url: url, resolvingAgainstBaseURL: true)
            scheme = components?.scheme?.lowercased()
            host = components?.host?.lowercased()
            port = components?.port ?? Origin.defaultPort(for: scheme)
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
/// is never sent to another host.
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
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(ImmichAPI.redirectedRequest(request, from: task.originalRequest?.url ?? response.url))
    }
}
