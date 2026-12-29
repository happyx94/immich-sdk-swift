import Foundation
import HTTPTypes
import OpenAPIRuntime

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Keeps shared-link keys and slugs (sent in the query) and a password in the server URL out of thrown errors, so
/// logging an error doesn't log a credential.
///
/// `ClientError` keeps its type, operation ID, status and headers, `URLError` its code. Only the secret values are
/// replaced with `REDACTED`. The inputs of the download calls keep their type with the key and slug replaced; any
/// other input that carries one becomes a stand-in that only describes it, since inputs can't be rebuilt generically.
enum SecretRedaction {
    static let placeholder = "REDACTED"

    /// Query parameters whose values grant access on their own.
    static let queryNames: Set<String> = ["key", "slug"]

    /// `error` with secrets replaced. Errors other than `ClientError` and `URLError` are returned as they are.
    static func redact(_ error: any Error) -> any Error {
        if let e = error as? ClientError { return redact(e) }
        if let e = error as? URLError { return redact(e, secrets: []) }
        return error
    }

    /// Runs `body` and redacts whatever it throws.
    static func redacting<T>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch { throw redact(error) }
    }

    static func redact(_ error: ClientError) -> ClientError {
        var e = error
        var secrets = Set<String>()
        if var request = e.request, let path = request.path {
            secrets.formUnion(querySecrets(inPath: path))
            request.path = redact(path: path)
            e.request = request
        }
        let inputSecrets = secretValues(in: e.operationInput)
        if !inputSecrets.isEmpty {
            secrets.formUnion(inputSecrets)
            e.operationInput =
                redactedInput(e.operationInput) ?? RedactedOperationInput(e.operationInput, secrets: inputSecrets)
        }
        if let base = e.baseURL {
            secrets.formUnion(urlSecrets(base.absoluteString))
            e.baseURL = redact(url: base)
        }
        if var response = e.response {
            for name in [HTTPField.Name.location, HTTPField.Name.contentLocation] {
                if let value = response.headerFields[name] { response.headerFields[name] = redact(urlString: value) }
            }
            e.response = response
        }
        e.causeDescription = scrub(e.causeDescription, secrets)
        if let u = e.underlyingError as? URLError {
            e.underlyingError = redact(u, secrets: secrets)
        } else if let nested = e.underlyingError as? ClientError {
            e.underlyingError = redact(nested)
        } else if !(e.underlyingError is ImmichError), type(of: e.underlyingError as Any) is NSError.Type {
            let ns = e.underlyingError as NSError
            e.underlyingError = NSError(
                domain: ns.domain, code: ns.code, userInfo: redact(userInfo: ns.userInfo, secrets: secrets))
        }
        return e
    }

    /// The download calls' inputs with the key and slug replaced, keeping their type. Nil for any other input.
    private static func redactedInput(_ input: any Sendable) -> (any Sendable)? {
        func hide(_ value: String?) -> String? { value == nil ? nil : placeholder }
        if var i = input as? Operations.DownloadAsset.Input {
            i.query.key = hide(i.query.key)
            i.query.slug = hide(i.query.slug)
            return i
        }
        if var i = input as? Operations.ViewAsset.Input {
            i.query.key = hide(i.query.key)
            i.query.slug = hide(i.query.slug)
            return i
        }
        if var i = input as? Operations.PlayAssetVideo.Input {
            i.query.key = hide(i.query.key)
            i.query.slug = hide(i.query.slug)
            return i
        }
        return nil
    }

    static func redact(_ error: URLError, secrets: Set<String>) -> URLError {
        URLError(error.code, userInfo: redact(userInfo: error.userInfo, secrets: secrets))
    }

    private static func redact(userInfo: [String: Any], secrets: Set<String>) -> [String: Any] {
        // Collect the secrets in the failing URLs first, so free text such as the message can be cleaned too.
        var secrets = secrets
        for value in userInfo.values {
            if let url = value as? URL {
                secrets.formUnion(urlSecrets(url.absoluteString))
            } else if let s = value as? String, s.contains("://") {
                secrets.formUnion(urlSecrets(s))
            }
        }
        var out: [String: Any] = [:]
        for (name, value) in userInfo {
            if let url = value as? URL {
                out[name] = redact(url: url)
            } else if let s = value as? String {
                out[name] = name == NSURLErrorFailingURLStringErrorKey ? redact(urlString: s) : scrub(s, secrets)
            } else if let u = value as? URLError {
                out[name] = redact(u, secrets: secrets)
            } else if let ns = value as? NSError {
                out[name] = NSError(
                    domain: ns.domain, code: ns.code, userInfo: redact(userInfo: ns.userInfo, secrets: secrets))
            } else {
                out[name] = value
            }
        }
        return out
    }

    /// `url` with its password and secret query values replaced.
    static func redact(url: URL) -> URL {
        URL(string: redact(urlString: url.absoluteString)) ?? URL(string: placeholder)!
    }

    /// The string form of ``redact(url:)``. A string that doesn't parse as a URL is replaced as a whole, since there
    /// is no telling which part is secret.
    static func redact(urlString: String) -> String {
        guard var c = URLComponents(string: urlString) else { return placeholder }
        if c.percentEncodedPassword != nil { c.percentEncodedPassword = placeholder }
        if let items = c.percentEncodedQueryItems {
            c.percentEncodedQueryItems = items.map { item in
                isSecretName(item.name) && item.value != nil ? URLQueryItem(name: item.name, value: placeholder) : item
            }
        }
        return c.string ?? placeholder
    }

    /// A request path such as `/assets/1/original?key=abc` with secret query values replaced.
    static func redact(path: String) -> String {
        guard let q = path.firstIndex(of: "?") else { return path }
        let pairs = path[path.index(after: q)...].split(separator: "&", omittingEmptySubsequences: false).map { pair in
            guard let eq = pair.firstIndex(of: "="), isSecretName(String(pair[..<eq])) else { return String(pair) }
            return String(pair[..<eq]) + "=" + placeholder
        }
        return String(path[..<q]) + "?" + pairs.joined(separator: "&")
    }

    private static func isSecretName(_ encoded: String) -> Bool {
        queryNames.contains(encoded.removingPercentEncoding ?? encoded)
    }

    private static func querySecrets(inPath path: String) -> Set<String> {
        guard let q = path.firstIndex(of: "?") else { return [] }
        var found = Set<String>()
        for pair in path[path.index(after: q)...].split(separator: "&") {
            guard let eq = pair.firstIndex(of: "="), isSecretName(String(pair[..<eq])) else { continue }
            let value = String(pair[pair.index(after: eq)...])
            found.insert(value)
            if let decoded = value.removingPercentEncoding { found.insert(decoded) }
        }
        return found
    }

    private static func urlSecrets(_ string: String) -> Set<String> {
        guard let c = URLComponents(string: string) else { return [] }
        var found = Set<String>()
        if let pw = c.percentEncodedPassword {
            found.insert(pw)
            if let decoded = pw.removingPercentEncoding { found.insert(decoded) }
        }
        if let q = c.percentEncodedQuery { found.formUnion(querySecrets(inPath: "?" + q)) }
        return found
    }

    /// Values of `key` and `slug` fields anywhere in a generated operation input.
    static func secretValues(in value: Any, depth: Int = 0) -> Set<String> {
        guard depth < 8 else { return [] }
        var found = Set<String>()
        for child in Mirror(reflecting: value).children {
            if let label = child.label, queryNames.contains(label), let s = unwrapString(child.value), !s.isEmpty {
                found.insert(s)
            } else {
                found.formUnion(secretValues(in: child.value, depth: depth + 1))
            }
        }
        return found
    }

    private static func unwrapString(_ value: Any) -> String? {
        if let s = value as? String { return s }
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle == .optional, let wrapped = mirror.children.first?.value else { return nil }
        return wrapped as? String
    }

    /// `text` with each secret (and its percent-encoded form) replaced. Values under 4 characters are left alone, so
    /// a short slug can't mangle ordinary words; the structured parts are redacted by name regardless of length.
    static func scrub(_ text: String, _ secrets: Set<String>) -> String {
        var text = text
        for secret in secrets.sorted(by: { $0.count > $1.count }) where secret.count >= 4 {
            text = text.replacingOccurrences(of: secret, with: placeholder)
            if let encoded = secret.addingPercentEncoding(withAllowedCharacters: .alphanumerics), encoded != secret {
                text = text.replacingOccurrences(of: encoded, with: placeholder)
            }
        }
        return text
    }
}

extension ImmichAPI {
    /// Returns `error` with shared-link keys and slugs and a server URL password replaced by `REDACTED`, for logging.
    ///
    /// Clients made with this package's initializers already do this for transport errors, for a connection dropped
    /// while reading a body, and for every error from this package's own helpers (downloads, uploads,
    /// `uploadMissing`, the search pages). A generated call made directly that fails after the response arrived, for
    /// example on a body it can't decode, throws an error the client never sees, so pass it through here before
    /// logging it. Errors other than `ClientError` and `URLError` come back unchanged.
    public static func redactingSecrets(_ error: any Error) -> any Error {
        SecretRedaction.redact(error)
    }
}

/// Stands in for a generated operation input that carried a shared-link key or slug. It describes the input the way
/// the input itself would, with those values replaced.
struct RedactedOperationInput: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let description: String

    init(_ input: any Sendable, secrets: Set<String>) {
        var text = String(describing: input)
        for secret in secrets.sorted(by: { $0.count > $1.count }) {
            // Strings print quoted inside a struct description; match the quoted form so short values are safe.
            text = text.replacingOccurrences(
                of: secret.debugDescription, with: SecretRedaction.placeholder.debugDescription)
        }
        description = text
    }

    var debugDescription: String { description }
}

/// Redacts errors thrown below it, and errors thrown while reading a response body. The `Client` initializers in this
/// package add it first, so it also covers errors from the other middlewares.
struct SecretRedactingMiddleware: ClientMiddleware {
    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        do {
            let (response, responseBody) = try await next(request, body, baseURL)
            return (response, responseBody?.redactingErrors())
        } catch {
            throw SecretRedaction.redact(error)
        }
    }
}

extension HTTPBody {
    /// The same body with any `URLError` thrown while reading it redacted, for a dropped connection mid-download.
    func redactingErrors() -> HTTPBody {
        HTTPBody(RedactingSequence(base: self), length: length, iterationBehavior: iterationBehavior)
    }

    private struct RedactingSequence: AsyncSequence, Sendable {
        typealias Element = HTTPBody.ByteChunk
        let base: HTTPBody

        struct AsyncIterator: AsyncIteratorProtocol {
            var base: HTTPBody.AsyncIterator

            mutating func next() async throws -> HTTPBody.ByteChunk? {
                do { return try await base.next() } catch { throw SecretRedaction.redact(error) }
            }
        }

        func makeAsyncIterator() -> AsyncIterator { AsyncIterator(base: base.makeAsyncIterator()) }
    }
}
