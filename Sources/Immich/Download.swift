import Foundation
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
    /// How much of one download has arrived.
    public struct DownloadProgress: Sendable, Hashable {
        /// Body bytes received so far.
        public var bytesReceived: Int64
        /// The `Content-Length` the server sent, or nil if it sent none. It also becomes nil once more bytes than that
        /// have arrived, which happens when a proxy compresses the response.
        public var totalBytes: Int64?

        public init(bytesReceived: Int64, totalBytes: Int64?) {
            self.bytesReceived = bytesReceived
            self.totalBytes = totalBytes
        }

        /// `bytesReceived` as a fraction of `totalBytes`, from 0 to 1, or nil if the total isn't known. An empty
        /// download counts as 1.
        public var fractionCompleted: Double? {
            guard let totalBytes else { return nil }
            return totalBytes > 0 ? Swift.min(1, Double(bytesReceived) / Double(totalBytes)) : 1
        }
    }

    /// Downloads an asset's thumbnail, preview or full-size image into memory.
    ///
    /// Wraps `viewAsset` (`GET /assets/{id}/thumbnail`). Immich makes thumbnails in a background job after upload,
    /// so for an asset uploaded a moment ago this can fail until the job has run.
    ///
    /// - Parameters:
    ///   - id: The asset ID.
    ///   - size: `.thumbnail` (small, for grids), `.preview` (screen size) or `.fullsize`.
    ///   - edited: Whether to get the edited version, if the asset has edits. The server's default is used if nil.
    ///   - maxBytes: Throws if the image is larger than this. Defaults to 64 MiB.
    /// - Returns: The image bytes. The format depends on the server's settings (WebP or JPEG by default).
    public func assetThumbnail(
        id: String,
        size: Components.Schemas.AssetMediaSize = .thumbnail,
        edited: Bool? = nil,
        maxBytes: Int = 64 << 20
    ) async throws -> Data {
        try await thumbnailData(id: id, size: size, edited: edited, maxBytes: maxBytes, progressHandler: nil)
    }

    /// Downloads an asset's thumbnail, preview or full-size image into memory, reporting progress.
    ///
    /// Same as ``assetThumbnail(id:size:edited:maxBytes:)``. `progress` is called as described for
    /// ``downloadAsset(id:to:edited:progress:)``.
    public func assetThumbnail(
        id: String,
        size: Components.Schemas.AssetMediaSize = .thumbnail,
        edited: Bool? = nil,
        maxBytes: Int = 64 << 20,
        progress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> Data {
        try await thumbnailData(id: id, size: size, edited: edited, maxBytes: maxBytes, progressHandler: progress)
    }

    private func thumbnailData(
        id: String,
        size: Components.Schemas.AssetMediaSize,
        edited: Bool?,
        maxBytes: Int,
        progressHandler: (@Sendable (DownloadProgress) -> Void)?
    ) async throws -> Data {
        let output = try await viewAsset(path: .init(id: id), query: .init(edited: edited, size: size))
        switch output {
        case .ok(let ok):
            let body = try ok.body.any
            guard let progressHandler else {
                return try await Data(collecting: body, upTo: maxBytes)
            }
            let counter = DownloadCounter(length: body.length, handler: progressHandler)
            let data = try await Data(collecting: counter.wrap(body), upTo: maxBytes)
            // A transport that doesn't throw on a cut-off body: keep the bytes but don't report them as complete.
            if case .known(let expected) = body.length, Int64(data.count) < expected { return data }
            counter.finish()
            return data
        case .undocumented(let status, _):
            throw ImmichError.unexpectedStatus(status, operation: "viewAsset")
        }
    }

    /// Downloads an asset's original file to disk, writing it as it arrives.
    ///
    /// Wraps `downloadAsset` (`GET /assets/{id}/original`). The file is written next to `destination` under a
    /// temporary name and moved into place once complete, replacing any file already there. If the download fails,
    /// the partial file is removed and `destination` is left as it was.
    ///
    /// On Apple platforms the default transport streams the response. On Linux, URLSession loads the whole response
    /// into memory first; to stream there, pass the AsyncHTTPClient transport from `Examples/AsyncHTTPClient`.
    ///
    /// - Parameters:
    ///   - id: The asset ID.
    ///   - destination: The file URL to write to. Its directory must exist.
    ///   - edited: Whether to get the edited version, if the asset has edits. The server's default is used if nil.
    /// - Returns: The number of bytes written.
    @discardableResult
    public func downloadAsset(id: String, to destination: URL, edited: Bool? = nil) async throws -> Int64 {
        try await downloadOriginal(id: id, to: destination, edited: edited, progressHandler: nil)
    }

    /// Downloads an asset's original file to disk, reporting progress.
    ///
    /// Same as ``downloadAsset(id:to:edited:)``, plus `progress`, which gets the bytes received so far and the
    /// `Content-Length` if the server sent one. It's called at most once per 1% of the length (and at least 256 KiB
    /// apart), plus once when the whole body has arrived. Without a length, calls come every 256 KiB. Values only go
    /// up, and nothing is reported after this returns. A download that fails gets no final call.
    ///
    /// Calls happen on the task running this method, one at a time, as each chunk is handed over, so keep them quick.
    /// On Apple platforms the default transport streams the response, so progress follows the network. With
    /// URLSession on Linux and Android the whole response arrives before the first chunk, so there progress runs from
    /// 0 to the end right after the transfer; pass the AsyncHTTPClient transport from `Examples/AsyncHTTPClient` to
    /// follow the network there.
    @discardableResult
    public func downloadAsset(
        id: String,
        to destination: URL,
        edited: Bool? = nil,
        progress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> Int64 {
        try await downloadOriginal(id: id, to: destination, edited: edited, progressHandler: progress)
    }

    private func downloadOriginal(
        id: String, to destination: URL, edited: Bool?, progressHandler: (@Sendable (DownloadProgress) -> Void)?
    ) async throws -> Int64 {
        let output = try await downloadAsset(path: .init(id: id), query: .init(edited: edited))
        let body: HTTPBody
        switch output {
        case .ok(let ok):
            body = try ok.body.any
        case .undocumented(let status, _):
            throw ImmichError.unexpectedStatus(status, operation: "downloadAsset")
        }
        let counter = progressHandler.map { DownloadCounter(length: body.length, handler: $0) }
        return try await FileDownload.write(body, to: destination, counter: counter)
    }
}

enum FileDownload {
    static func write(_ body: HTTPBody, to destination: URL, counter: DownloadCounter? = nil) async throws -> Int64 {
        let directory = destination.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".immich-\(UUID().uuidString).part")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporary.path])
        }
        var moved = false
        defer {
            if !moved { try? FileManager.default.removeItem(at: temporary) }
        }

        let handle = try FileHandle(forWritingTo: temporary)
        var written: Int64 = 0
        do {
            for try await chunk in body {
                try handle.write(contentsOf: chunk)
                written += Int64(chunk.count)
                counter?.add(chunk.count)
            }
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }

        // Only a short body is an error. A proxy that compresses the response makes URLSession report the
        // compressed length while handing over the decompressed bytes, so more than expected is normal.
        if case .known(let expected) = body.length, written < expected {
            throw IncompleteDownloadError(expected: expected, received: written)
        }

        // rename(2) replaces an existing file in one step, so readers never see a half-written destination.
        guard rename(temporary.path, destination.path) == 0 else {
            let code = errno
            throw CocoaError(
                .fileWriteUnknown,
                userInfo: [
                    NSFilePathErrorKey: destination.path,
                    NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(code)),
                ])
        }
        moved = true
        counter?.finish()
        return written
    }
}

/// Thrown by ``Client/downloadAsset(id:to:edited:)`` and ``Client/downloadAsset(id:to:edited:progress:)`` when the
/// server announced a length and the body ended before it.
public struct IncompleteDownloadError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The `Content-Length` the server sent.
    public var expected: Int64
    /// The bytes actually received.
    public var received: Int64

    public var description: String {
        "Download ended after \(received) of \(expected) bytes"
    }
}

/// Counts one download's bytes and passes progress on, throttled like uploads: at most once per 1% of the length (at
/// least ``ProgressThrottle/minimumStep`` apart), plus once at ``finish()``. The handler is called without the lock, so
/// values only go up as long as one reader at a time feeds it, which is how every caller uses it.
final class DownloadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private let handler: @Sendable (Client.DownloadProgress) -> Void
    private let step: Int64
    private var total: Int64?
    private var received: Int64 = 0
    /// `received` at the last report, -1 before the first.
    private var last: Int64 = -1

    convenience init(length: HTTPBody.Length, handler: @escaping @Sendable (Client.DownloadProgress) -> Void) {
        var total: Int64?
        if case .known(let n) = length { total = n }
        self.init(total: total, startingAt: 0, handler: handler)
    }

    /// A counter for a download that continues after `offset` bytes received earlier. `total` includes them.
    init(total: Int64?, startingAt offset: Int64, handler: @escaping @Sendable (Client.DownloadProgress) -> Void) {
        self.total = total
        received = offset
        step = Swift.max((total ?? 0) / 100, ProgressThrottle.minimumStep)
        self.handler = handler
    }

    /// Adds `count` received bytes and reports them if a step has passed.
    func add(_ count: Int) {
        lock.lock()
        received += Int64(count)
        // More than announced means the length was for a compressed body, so it says nothing about the rest.
        if let known = total, received > known { total = nil }
        var report: Client.DownloadProgress?
        if received != last, received - Swift.max(last, 0) >= step {
            last = received
            report = .init(bytesReceived: received, totalBytes: total)
        }
        lock.unlock()
        if let report { handler(report) }
    }

    /// Reports the final count, unless it was just reported.
    func finish() {
        lock.lock()
        var report: Client.DownloadProgress?
        if received != last {
            last = received
            report = .init(bytesReceived: received, totalBytes: total)
        }
        lock.unlock()
        if let report { handler(report) }
    }

    /// `body` with each chunk counted as it's read. Only for a body read once.
    func wrap(_ body: HTTPBody) -> HTTPBody {
        HTTPBody(Counted(base: body, counter: self), length: body.length, iterationBehavior: .single)
    }

    private struct Counted: AsyncSequence, Sendable {
        typealias Element = HTTPBody.ByteChunk
        let base: HTTPBody
        let counter: DownloadCounter

        struct AsyncIterator: AsyncIteratorProtocol {
            var base: HTTPBody.AsyncIterator
            let counter: DownloadCounter

            mutating func next() async throws -> HTTPBody.ByteChunk? {
                guard let chunk = try await base.next() else { return nil }
                counter.add(chunk.count)
                return chunk
            }
        }

        func makeAsyncIterator() -> AsyncIterator {
            AsyncIterator(base: base.makeAsyncIterator(), counter: counter)
        }
    }
}
