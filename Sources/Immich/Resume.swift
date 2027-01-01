import Foundation
import HTTPTypes
import OpenAPIRuntime

#if canImport(Darwin)
    import Darwin
#elseif canImport(Android)
    import Android
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

extension Client {
    /// Which file ``resumableDownload(id:to:source:progress:)`` fetches.
    public enum DownloadSource: Sendable, Hashable {
        /// The original file. `edited` asks for the edited version if the asset has edits; nil leaves it to the
        /// server.
        case original(edited: Bool? = nil)
        /// The playback video: the version Immich transcoded for playback if it made one, otherwise the original.
        case videoPlayback
    }

    /// A shared link to download through, for
    /// ``resumableDownload(id:to:source:sharedLink:progress:)``.
    public enum SharedLinkAccess: Sendable, Hashable {
        /// The link's key, the last part of its `/share/` URL.
        case key(String)
        /// The link's custom slug.
        case slug(String)
    }

    /// Downloads an asset's playback video to disk, writing it as it arrives.
    ///
    /// Wraps `playAssetVideo` (`GET /assets/{id}/video/playback`), which serves the version Immich transcoded for
    /// playback if it made one, otherwise the original file. For an asset that isn't a video the server answers 404,
    /// thrown as ``ImmichError/unexpectedStatus(_:operation:)``. The file is written and moved into place the same way
    /// as ``downloadAsset(id:to:edited:)``.
    ///
    /// - Returns: The number of bytes written.
    @discardableResult
    public func downloadVideoPlayback(id: String, to destination: URL) async throws -> Int64 {
        try await videoPlayback(id: id, to: destination, progressHandler: nil)
    }

    /// Downloads an asset's playback video to disk, reporting progress.
    ///
    /// Same as ``downloadVideoPlayback(id:to:)``. `progress` is called as described for
    /// ``downloadAsset(id:to:edited:progress:)``.
    @discardableResult
    public func downloadVideoPlayback(
        id: String,
        to destination: URL,
        progress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> Int64 {
        try await videoPlayback(id: id, to: destination, progressHandler: progress)
    }

    private func videoPlayback(
        id: String, to destination: URL, progressHandler: (@Sendable (DownloadProgress) -> Void)?
    ) async throws -> Int64 {
        let output = try await playAssetVideo(path: .init(id: id))
        let body: HTTPBody
        switch output {
        case .ok(let ok):
            body = try ok.body.any
        case .undocumented(let status, _):
            throw ImmichError.unexpectedStatus(status, operation: "playAssetVideo")
        }
        let counter = progressHandler.map { DownloadCounter(length: body.length, handler: $0) }
        return try await FileDownload.write(body, to: destination, counter: counter)
    }

    /// Downloads an asset's original file or playback video to disk, picking up where an earlier call left off.
    ///
    /// Data goes to `destination` + `.part`, and the response's validator (its `ETag`, or `Last-Modified` if there is
    /// none) to `destination` + `.part.meta`. If the download fails or the task is cancelled, both files stay, and the
    /// next call for the same destination asks only for the rest: a `Range` request with `If-Range` set to that
    /// validator. A 206 answer whose `Content-Range` lines up with the partial file is appended. A 200 answer (the
    /// file changed on the server, or it ignored the range) starts over. Once complete, the size is checked against
    /// the server's, the file is moved to `destination` (replacing any file there) and the `.meta` file is removed.
    ///
    /// If the server sends no validator, a failed download is removed instead, since there is no safe way to resume
    /// it. Immich serves originals and playback videos with an `ETag` and supports ranges for both. Requests ask for
    /// an unencoded body (`Accept-Encoding: identity`) so offsets refer to the file itself.
    ///
    /// Ranges need the middleware that the `Client` initializers in this package add. A client made with the
    /// generated `init(serverURL:configuration:transport:middlewares:)` still downloads, but always from the start.
    /// A partial file is only resumed by a call for the same asset ID and source.
    ///
    /// Resuming needs a transport that streams. URLSession on Linux and Android hands over a response only once it
    /// has all arrived, so with the default transport there a dropped connection leaves nothing to resume; pass the
    /// AsyncHTTPClient transport from `Examples/AsyncHTTPClient` if you need it there.
    ///
    /// Don't run two calls for the same destination at once.
    ///
    /// - Parameters:
    ///   - id: The asset ID.
    ///   - destination: The file URL to write to. Its directory must exist.
    ///   - source: `.original()` (the default) or `.videoPlayback`.
    ///   - progress: Called as described for ``downloadAsset(id:to:edited:progress:)``, except that `bytesReceived`
    ///     starts at the bytes already on disk and `totalBytes` is the size of the whole file.
    /// - Returns: The size of the finished file.
    @discardableResult
    public func resumableDownload(
        id: String,
        to destination: URL,
        source: DownloadSource = .original(),
        progress: (@Sendable (DownloadProgress) -> Void)? = nil
    ) async throws -> Int64 {
        try await resumable(id: id, to: destination, source: source, link: nil, progress: progress)
    }

    /// Downloads an asset through a shared link, picking up where an earlier call left off.
    ///
    /// Works like ``resumableDownload(id:to:source:progress:)``, but makes the requests as the shared link, so no
    /// API key or login is needed. Immich serves files to a link with the same `ETag` and range support, so the
    /// download resumes the same way. Through a link Immich always serves the edited version of the original, and the
    /// original needs a link that allows downloads; an asset outside the link, or an original through a link that
    /// doesn't allow downloads, throws ``ImmichError/unexpectedStatus(_:operation:)`` with 404. An empty key or slug
    /// sends no link. The key travels in the query string, so keep request URLs out of logs; it is not written to the
    /// `.meta` file. A partial original from a link is not resumed by a call without one.
    ///
    /// - Parameters:
    ///   - id: The asset ID.
    ///   - destination: The file URL to write to. Its directory must exist.
    ///   - source: `.original()` (the default) or `.videoPlayback`.
    ///   - sharedLink: The link's key or slug.
    ///   - progress: Called as for ``resumableDownload(id:to:source:progress:)``.
    /// - Returns: The size of the finished file.
    @discardableResult
    public func resumableDownload(
        id: String,
        to destination: URL,
        source: DownloadSource = .original(),
        sharedLink: SharedLinkAccess,
        progress: (@Sendable (DownloadProgress) -> Void)? = nil
    ) async throws -> Int64 {
        try await resumable(id: id, to: destination, source: source, link: sharedLink, progress: progress)
    }

    private func resumable(
        id: String,
        to destination: URL,
        source: DownloadSource,
        link: SharedLinkAccess?,
        progress: (@Sendable (DownloadProgress) -> Void)?
    ) async throws -> Int64 {
        let part = URL(fileURLWithPath: destination.path + ".part")
        let meta = URL(fileURLWithPath: destination.path + ".part.meta")
        let shared = link?.keyValue.nonEmpty != nil || link?.slugValue.nonEmpty != nil
        let key = "\(id) \(source.key(shared: shared))"
        let state = ResumeState.read(part: part, meta: meta, key: key)
        var result = try await resumeAttempt(
            id: id, source: source, link: link, key: key, part: part, meta: meta, state: state, progress: progress)
        if case .startOver = result {
            // The partial file didn't line up with what the server sent. Drop it and start over without a range.
            try? FileManager.default.removeItem(at: part)
            try? FileManager.default.removeItem(at: meta)
            result = try await resumeAttempt(
                id: id, source: source, link: link, key: key, part: part, meta: meta, state: nil, progress: progress)
        }
        guard case .done(let size, let counter) = result else {
            throw ImmichError.unexpectedStatus(206, operation: source.operation)
        }
        guard rename(part.path, destination.path) == 0 else {
            let code = errno
            throw CocoaError(
                .fileWriteUnknown,
                userInfo: [
                    NSFilePathErrorKey: destination.path,
                    NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(code)),
                ])
        }
        try? FileManager.default.removeItem(at: meta)
        counter?.finish()
        return size
    }

    private enum AttemptResult {
        case done(Int64, DownloadCounter?)
        case startOver
    }

    private func resumeAttempt(
        id: String,
        source: DownloadSource,
        link: SharedLinkAccess?,
        key: String,
        part: URL,
        meta: URL,
        state: ResumeState?,
        progress: (@Sendable (DownloadProgress) -> Void)?
    ) async throws -> AttemptResult {
        var fields = HTTPFields()
        fields[.acceptEncoding] = "identity"
        if let state {
            fields[.range] = "bytes=\(state.offset)-"
            fields[.ifRange] = state.validator
        }
        let exchange = RangeExchange(operationID: source.operation, fields: fields)
        let (status, payloadHeaders, body) = try await SecretRedaction.redacting {
            try await RangeExchange.$current.withValue(exchange) {
                try await self.requestDownload(id: id, source: source, link: link)
            }
        }
        let headers = payloadHeaders ?? exchange.responseFields ?? HTTPFields()

        var offset: Int64 = 0
        var total: Int64?
        if let body, case .known(let n) = body.length { total = n }
        switch status {
        case 206 where state != nil:
            guard let state, let range = ContentRange(headers[.contentRange]), range.start == state.offset,
                range.end == range.size - 1, state.total == nil || state.total == range.size,
                !Self.isEncoded(headers)
            else { return .startOver }
            offset = range.start
            total = range.size
        case 416 where state != nil:
            // The partial file may already hold everything, for example if an earlier call stopped just before the
            // rename.
            if let state, let size = ContentRange.unsatisfiedSize(headers[.contentRange]), size == state.offset,
                size == state.total
            {
                return .done(size, progress.map { DownloadCounter(total: size, startingAt: size, handler: $0) })
            }
            return .startOver
        case 200:
            break
        default:
            throw ImmichError.unexpectedStatus(status, operation: source.operation)
        }
        guard let body else { throw ImmichError.unexpectedStatus(status, operation: source.operation) }

        var validator = headers[.eTag] ?? headers[.lastModified]
        if validator == nil, offset > 0 {
            // A proxy may drop the header on a 206. The If-Range check passed, so the saved one still holds.
            validator = state?.validator
        }
        if Self.isEncoded(headers) {
            validator = nil
            total = nil
        }
        if let v = validator, v.isEmpty || v.contains("\n") { validator = nil }

        let handle = try ResumeState.open(part: part, at: offset)
        if offset == 0 {
            try? FileManager.default.removeItem(at: meta)
            if let validator {
                do {
                    try ResumeState.write(meta: meta, key: key, validator: validator, total: total)
                } catch {
                    try? handle.close()
                    try? FileManager.default.removeItem(at: part)
                    throw error
                }
            }
        }

        let counter = progress.map { DownloadCounter(total: total, startingAt: offset, handler: $0) }
        var size = offset
        do {
            for try await chunk in body {
                try handle.write(contentsOf: chunk)
                size += Int64(chunk.count)
                counter?.add(chunk.count)
            }
            if let total, size != total {
                throw IncompleteDownloadError(expected: total, received: size)
            }
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            // Keep what arrived for the next call when it can be resumed. A body longer than announced can't be.
            let resumable = validator != nil && (total.map { size < $0 } ?? true)
            if !resumable {
                try? FileManager.default.removeItem(at: part)
                try? FileManager.default.removeItem(at: meta)
            }
            throw SecretRedaction.redact(error)
        }
        return .done(size, counter)
    }

    private static func isEncoded(_ headers: HTTPFields) -> Bool {
        guard let encoding = headers[.contentEncoding] else { return false }
        return encoding.lowercased() != "identity"
    }

    /// Sends the request and returns the status, the headers when the generated client exposes them, and the body.
    private func requestDownload(
        id: String, source: DownloadSource, link: SharedLinkAccess?
    ) async throws -> (Int, HTTPFields?, HTTPBody?) {
        let linkKey = link?.keyValue.nonEmpty
        let linkSlug = link?.slugValue.nonEmpty
        switch source {
        case .original(let edited):
            switch try await downloadAsset(path: .init(id: id), query: .init(edited: edited, key: linkKey, slug: linkSlug)) {
            case .ok(let ok): return (200, nil, try ok.body.any)
            case .undocumented(let status, let payload): return (status, payload.headerFields, payload.body)
            }
        case .videoPlayback:
            switch try await playAssetVideo(path: .init(id: id), query: .init(key: linkKey, slug: linkSlug)) {
            case .ok(let ok): return (200, nil, try ok.body.any)
            case .undocumented(let status, let payload): return (status, payload.headerFields, payload.body)
            }
        }
    }
}

extension Client.SharedLinkAccess {
    var keyValue: String? {
        if case .key(let key) = self { return key }
        return nil
    }

    var slugValue: String? {
        if case .slug(let slug) = self { return slug }
        return nil
    }
}

extension Client.DownloadSource {
    var operation: String {
        switch self {
        case .original: return "downloadAsset"
        case .videoPlayback: return "playAssetVideo"
        }
    }

    /// Names the version in the `.meta` file, so a partial file is only resumed by a call for the same one.
    /// A shared link always gets the edited original, so its partial files get their own name.
    func key(shared: Bool) -> String {
        switch self {
        case .original where shared: return "original shared"
        case .original(nil): return "original"
        case .original(let edited?): return "original edited=\(edited)"
        case .videoPlayback: return "playback"
        }
    }
}

/// What is known about a partial download on disk.
struct ResumeState: Equatable {
    static let header = "immich-resume 1"

    var offset: Int64
    var validator: String
    var total: Int64?

    /// Reads the `.part` and `.meta` files. Anything unexpected means there is nothing to resume.
    static func read(part: URL, meta: URL, key: String) -> ResumeState? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: part.path),
            attributes[.type] as? FileAttributeType == .typeRegular,
            let size = (attributes[.size] as? NSNumber)?.int64Value, size > 0,
            let data = try? Data(contentsOf: meta), data.count <= 4096,
            let text = String(data: data, encoding: .utf8)
        else { return nil }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" { lines.removeLast() }
        guard lines.count == 4, lines[0] == header, lines[1] == key, !lines[2].isEmpty, let total = Int64(lines[3]),
            total >= -1
        else { return nil }
        if total >= 0, size > total { return nil }
        return ResumeState(offset: size, validator: lines[2], total: total >= 0 ? total : nil)
    }

    static func write(meta: URL, key: String, validator: String, total: Int64?) throws {
        try Data("\(header)\n\(key)\n\(validator)\n\(total ?? -1)\n".utf8).write(to: meta)
    }

    /// Opens the `.part` file for writing at `offset`, dropping anything after it.
    static func open(part: URL, at offset: Int64) throws -> FileHandle {
        if let type = (try? FileManager.default.attributesOfItem(atPath: part.path))?[.type] as? FileAttributeType,
            type != .typeRegular, type != .typeSymbolicLink
        {
            throw NotARegularFileError(path: part.path)
        }
        if offset == 0 {
            try? FileManager.default.removeItem(at: part)
            guard FileManager.default.createFile(atPath: part.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: part.path])
            }
        }
        let handle = try FileHandle(forWritingTo: part)
        do {
            try handle.truncate(atOffset: UInt64(offset))
            try handle.seek(toOffset: UInt64(offset))
        } catch {
            try? handle.close()
            throw error
        }
        return handle
    }
}

/// A parsed `Content-Range: bytes start-end/size` with a known size.
struct ContentRange: Equatable {
    var start: Int64
    var end: Int64
    var size: Int64

    init?(_ value: String?) {
        guard let value, value.hasPrefix("bytes ") else { return nil }
        let rest = value.dropFirst(6)
        let parts = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let bounds = parts[0].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]), let size = Int64(parts[1]),
            start >= 0, end >= start, size > end
        else { return nil }
        self.start = start
        self.end = end
        self.size = size
    }

    /// The size in a 416 answer's `bytes */size`.
    static func unsatisfiedSize(_ value: String?) -> Int64? {
        guard let value, value.hasPrefix("bytes */"), let size = Int64(value.dropFirst(8)), size >= 0 else {
            return nil
        }
        return size
    }
}

/// Headers to add to one download request, and the response headers seen for it. Passed to
/// ``RangeHeadersMiddleware`` through a task-local value, so other requests are left alone. With `keepsBody` it also
/// keeps the response body, for operations whose generated code drops it (the sync stream).
final class RangeExchange: @unchecked Sendable {
    @TaskLocal static var current: RangeExchange?

    let operationID: String
    let fields: HTTPFields
    let keepsBody: Bool
    private let lock = NSLock()
    private var response: HTTPFields?
    private var body: HTTPBody?

    init(operationID: String, fields: HTTPFields, keepsBody: Bool = false) {
        self.operationID = operationID
        self.fields = fields
        self.keepsBody = keepsBody
    }

    var responseFields: HTTPFields? {
        lock.lock()
        defer { lock.unlock() }
        return response
    }

    var responseBody: HTTPBody? {
        lock.lock()
        defer { lock.unlock() }
        return body
    }

    func record(_ fields: HTTPFields, body: HTTPBody? = nil) {
        lock.lock()
        response = fields
        if keepsBody { self.body = body }
        lock.unlock()
    }
}

/// Adds the range headers of the current ``RangeExchange`` to its request and records the response headers. Does
/// nothing for any other request. The `Client` initializers in this package add it last.
struct RangeHeadersMiddleware: ClientMiddleware {
    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        guard let exchange = RangeExchange.current, exchange.operationID == operationID else {
            return try await next(request, body, baseURL)
        }
        var request = request
        for field in exchange.fields { request.headerFields[field.name] = field.value }
        let (response, responseBody) = try await next(request, body, baseURL)
        exchange.record(response.headerFields, body: responseBody)
        return (response, responseBody)
    }
}
