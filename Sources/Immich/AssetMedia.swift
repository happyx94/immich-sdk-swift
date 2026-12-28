import Foundation
import HTTPTypes
import OpenAPIRuntime

extension Client {
    /// Options for ``openOriginal(id:options:progress:)``, ``openThumbnail(id:size:options:progress:)`` and
    /// ``openVideoPlayback(id:options:progress:)``. The defaults fetch the same file as the other download methods.
    public struct DownloadOptions: Sendable, Hashable {
        /// Whether to get the edited version, if the asset has edits. Nil leaves it to the server, which serves the
        /// unedited file. ``openVideoPlayback(id:options:progress:)`` ignores it: Immich has no edited playback video.
        public var edited: Bool?
        /// Makes the request as a shared link, using the link's key (the last part of its `/share/` URL). The server
        /// then lets you see only the assets in that link, always serves the edited version, and, for
        /// ``openOriginal(id:options:progress:)``, needs a link that allows downloads. Anything outside that gets a 404.
        /// The client's own credentials are still sent but not used.
        public var sharedLinkKey: String?
        /// The same for a link with a custom slug. If both are set, the server uses the key.
        public var sharedLinkSlug: String?
        /// An ETag from an earlier ``AssetMedia``. If the file is unchanged, the server answers 304 and the call
        /// throws ``NotModifiedError`` instead of returning a body.
        ///
        /// Sending it needs the middleware that the `Client` initializers in this package add. A client made with
        /// the generated `init(serverURL:configuration:transport:middlewares:)` doesn't send it, and gets no headers
        /// back in ``AssetMedia`` either.
        public var ifNoneMatch: String?

        public init(
            edited: Bool? = nil, sharedLinkKey: String? = nil, sharedLinkSlug: String? = nil, ifNoneMatch: String? = nil
        ) {
            self.edited = edited
            self.sharedLinkKey = sharedLinkKey
            self.sharedLinkSlug = sharedLinkSlug
            self.ifNoneMatch = ifNoneMatch
        }
    }

    /// An open file from the server. Read `body` once.
    public struct AssetMedia: Sendable {
        /// The file's bytes, streamed if the transport streams.
        public var body: HTTPBody
        /// The `Content-Type`, such as `image/webp`.
        public var contentType: String?
        /// The body size, or nil if the server didn't send one.
        public var contentLength: Int64?
        /// Identifies this version of the file. Pass it as ``DownloadOptions/ifNoneMatch`` to skip the download next
        /// time if it hasn't changed.
        public var etag: String?
        /// The file's modification time, if sent.
        public var lastModified: Date?
        /// The name from `Content-Disposition`. Immich sends the asset's file name (its storage template name if the
        /// template is on), and for a thumbnail that name with the size added. Through a shared link that hides metadata, thumbnails are named after the asset ID.
        public var fileName: String?

        public init(
            body: HTTPBody, contentType: String? = nil, contentLength: Int64? = nil, etag: String? = nil,
            lastModified: Date? = nil, fileName: String? = nil
        ) {
            self.body = body
            self.contentType = contentType
            self.contentLength = contentLength
            self.etag = etag
            self.lastModified = lastModified
            self.fileName = fileName
        }
    }

    /// Opens an asset's original file (`GET /assets/{id}/original`).
    ///
    /// - Parameters:
    ///   - id: The asset ID.
    ///   - options: Edited version, shared link and ETag.
    ///   - progress: Called as `body` is read, at most once per 1% of the length (and at least 256 KiB apart), plus
    ///     once when it has been read to the end. A body cut short gets no final call when its length is known.
    public func openOriginal(
        id: String, options: DownloadOptions = .init(), progress: (@Sendable (DownloadProgress) -> Void)? = nil
    ) async throws -> AssetMedia {
        try await open(operationID: "downloadAsset", options: options, progress: progress) {
            switch try await self.downloadAsset(
                path: .init(id: id),
                query: .init(edited: options.edited, key: options.sharedLinkKey.nonEmpty, slug: options.sharedLinkSlug.nonEmpty))
            {
            case .ok(let ok): return (200, nil, try ok.body.any)
            case .undocumented(let status, let payload): return (status, payload.headerFields, payload.body)
            }
        }
    }

    /// Opens a resized image of an asset (`GET /assets/{id}/thumbnail`), as described for
    /// ``assetThumbnail(id:size:edited:maxBytes:)``.
    ///
    /// For `.fullsize` Immich may redirect: to the original file when it's a web-friendly image and the edited version
    /// wasn't asked for (through a shared link it always is), or to the preview when there is no full-size image. The
    /// transport follows the redirect, and the result describes the file finally served. The original needs download
    /// permission.
    ///
    /// `options` and `progress` work as for ``openOriginal(id:options:progress:)``.
    public func openThumbnail(
        id: String,
        size: Components.Schemas.AssetMediaSize = .thumbnail,
        options: DownloadOptions = .init(),
        progress: (@Sendable (DownloadProgress) -> Void)? = nil
    ) async throws -> AssetMedia {
        try await open(operationID: "viewAsset", options: options, progress: progress) {
            switch try await self.viewAsset(
                path: .init(id: id),
                query: .init(
                    edited: options.edited, key: options.sharedLinkKey.nonEmpty, size: size, slug: options.sharedLinkSlug.nonEmpty))
            {
            case .ok(let ok): return (200, nil, try ok.body.any)
            case .undocumented(let status, let payload): return (status, payload.headerFields, payload.body)
            }
        }
    }

    /// Opens an asset's playback video (`GET /assets/{id}/video/playback`), as described for
    /// ``downloadVideoPlayback(id:to:)``. ``DownloadOptions/edited`` is ignored.
    ///
    /// `options` and `progress` work as for ``openOriginal(id:options:progress:)``.
    public func openVideoPlayback(
        id: String, options: DownloadOptions = .init(), progress: (@Sendable (DownloadProgress) -> Void)? = nil
    ) async throws -> AssetMedia {
        try await open(operationID: "playAssetVideo", options: options, progress: progress) {
            switch try await self.playAssetVideo(
                path: .init(id: id), query: .init(key: options.sharedLinkKey.nonEmpty, slug: options.sharedLinkSlug.nonEmpty))
            {
            case .ok(let ok): return (200, nil, try ok.body.any)
            case .undocumented(let status, let payload): return (status, payload.headerFields, payload.body)
            }
        }
    }

    private func open(
        operationID: String,
        options: DownloadOptions,
        progress: (@Sendable (DownloadProgress) -> Void)?,
        request: @Sendable () async throws -> (Int, HTTPFields?, HTTPBody?)
    ) async throws -> AssetMedia {
        var fields = HTTPFields()
        if let etag = options.ifNoneMatch.nonEmpty { fields[.ifNoneMatch] = etag }
        let exchange = RangeExchange(operationID: operationID, fields: fields)
        let (status, payloadHeaders, body) = try await SecretRedaction.redacting {
            try await RangeExchange.$current.withValue(exchange) {
                try await request()
            }
        }
        let headers = payloadHeaders ?? exchange.responseFields ?? HTTPFields()
        if status == 304 { throw NotModifiedError(etag: headers[.eTag]) }
        guard status == 200, var body else { throw ImmichError.unexpectedStatus(status, operation: operationID) }
        body = body.redactingErrors()

        var length: Int64?
        if case .known(let n) = body.length { length = n }
        return AssetMedia(
            body: progress.map { DownloadCounter(length: body.length, handler: $0).wrapToEnd(body) } ?? body,
            contentType: headers[.contentType],
            contentLength: length,
            etag: headers[.eTag],
            lastModified: headers[.lastModified].flatMap(HTTPDate.parse),
            fileName: ContentDisposition.fileName(headers[.contentDisposition])
        )
    }
}

/// Thrown when ``Client/DownloadOptions/ifNoneMatch`` matched and the server answered 304 Not Modified.
public struct NotModifiedError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The ETag the server sent with the 304, usually the same one.
    public var etag: String?

    public init(etag: String?) {
        self.etag = etag
    }

    public var description: String { "Not modified (HTTP 304)" }
}

enum HTTPDate {
    /// Parses an IMF-fixdate such as `Mon, 28 Dec 2026 10:00:00 GMT`, the form HTTP servers send.
    static func parse(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.date(from: value)
    }
}

enum ContentDisposition {
    /// The file name in a `Content-Disposition` value: the RFC 5987 `filename*=UTF-8'lang'...` form Immich uses, else
    /// a plain `filename=`. Only the last path part is kept, and an empty name, `.` or `..` gives nil.
    static func fileName(_ value: String?) -> String? {
        guard let value else { return nil }
        var plain: String?
        var extended: String?
        for part in value.split(separator: ";", omittingEmptySubsequences: false).dropFirst() {
            let pair = part.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let name = pair[0].trimmingCharacters(in: .whitespaces).lowercased()
            var raw = pair[1].trimmingCharacters(in: .whitespaces)
            if name == "filename*" {
                let pieces = raw.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                guard pieces.count == 3, pieces[0].lowercased() == "utf-8",
                    let decoded = String(pieces[2]).removingPercentEncoding
                else { continue }
                extended = decoded
            } else if name == "filename" {
                if raw.count >= 2, raw.hasPrefix("\""), raw.hasSuffix("\"") {
                    raw = String(raw.dropFirst().dropLast()).replacingOccurrences(of: "\\\"", with: "\"")
                }
                plain = raw
            }
        }
        var name = extended.flatMap { $0.isEmpty ? nil : $0 } ?? plain ?? ""
        if let slash = name.lastIndex(where: { $0 == "/" || $0 == "\\" }) {
            name = String(name[name.index(after: slash)...])
        }
        return name.isEmpty || name == "." || name == ".." ? nil : name
    }
}

extension Optional where Wrapped == String {
    /// nil for nil or "", so an empty option is left out like in the Go client.
    var nonEmpty: String? {
        guard let self, !self.isEmpty else { return nil }
        return self
    }
}

extension DownloadCounter {
    /// `body` with each chunk counted as it's read, and a final report once it ends, unless it ended short of a
    /// known length. Only for a body read once.
    func wrapToEnd(_ body: HTTPBody) -> HTTPBody {
        var expected: Int64?
        if case .known(let n) = body.length { expected = n }
        return HTTPBody(
            CountedToEnd(base: body, counter: self, expected: expected), length: body.length,
            iterationBehavior: .single)
    }

    private struct CountedToEnd: AsyncSequence, Sendable {
        typealias Element = HTTPBody.ByteChunk
        let base: HTTPBody
        let counter: DownloadCounter
        let expected: Int64?

        struct AsyncIterator: AsyncIteratorProtocol {
            var base: HTTPBody.AsyncIterator
            let counter: DownloadCounter
            let expected: Int64?
            var seen: Int64 = 0
            var ended = false

            mutating func next() async throws -> HTTPBody.ByteChunk? {
                if ended { return nil }
                guard let chunk = try await base.next() else {
                    ended = true
                    if expected.map({ seen >= $0 }) ?? true { counter.finish() }
                    return nil
                }
                seen += Int64(chunk.count)
                counter.add(chunk.count)
                // Report the end as soon as the announced length is in, for readers that stop there.
                if let expected, seen >= expected { counter.finish() }
                return chunk
            }
        }

        func makeAsyncIterator() -> AsyncIterator {
            AsyncIterator(base: base.makeAsyncIterator(), counter: counter, expected: expected)
        }
    }
}
