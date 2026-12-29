import Foundation
import OpenAPIRuntime

extension Client {
    /// The result of an upload.
    public struct UploadResult: Sendable, Hashable {
        /// The asset ID. For a duplicate, the ID of the asset already on the server.
        public var id: String
        /// True if the server already had this file (matched by checksum) and kept the existing asset.
        public var isDuplicate: Bool
    }

    /// How much of one file has been sent.
    public struct UploadProgress: Sendable, Hashable {
        /// File bytes sent so far. See ``Client/uploadAsset(fileURL:isFavorite:sendChecksum:progress:)`` for how
        /// they are counted on each platform.
        public var bytesSent: Int64
        /// The file size.
        public var totalBytes: Int64

        public init(bytesSent: Int64, totalBytes: Int64) {
            self.bytesSent = bytesSent
            self.totalBytes = totalBytes
        }

        /// `bytesSent` as a fraction of `totalBytes`, from 0 to 1. An empty file counts as 1.
        public var fractionCompleted: Double {
            totalBytes > 0 ? Double(bytesSent) / Double(totalBytes) : 1
        }
    }

    /// Uploads a photo or video.
    ///
    /// Wraps `uploadAsset(_:)`, which takes a multipart body part by part.
    ///
    /// - Parameters:
    ///   - data: The file contents.
    ///   - filename: The original file name, for example `IMG_0001.HEIC`.
    ///   - createdAt: When the photo or video was taken or created.
    ///   - modifiedAt: When the file was last modified. Defaults to `createdAt`.
    ///   - isFavorite: Marks the asset as a favorite.
    ///   - checksum: The file's SHA-1, hex or base64 encoded, sent as `x-immich-checksum`. If the server already has
    ///     an asset with that checksum, it skips storing and processing this upload and answers with a duplicate of
    ///     that asset, so the value must really be this file's: use `ImmichAPI.sha1Checksum(of:)`. Without it the
    ///     server still spots duplicates itself after the upload. The body is sent either way; to avoid sending
    ///     files the server has, ask `checkBulkUpload(body:)` first.
    public func uploadAsset(
        data: Data,
        filename: String,
        createdAt: Date,
        modifiedAt: Date? = nil,
        isFavorite: Bool = false,
        checksum: String? = nil
    ) async throws -> UploadResult {
        try await uploadAsset(
            body: HTTPBody(data), filename: filename, createdAt: createdAt, modifiedAt: modifiedAt,
            isFavorite: isFavorite, checksum: checksum)
    }

    /// Uploads a photo or video from an `HTTPBody`, so large files can be streamed instead of loaded into memory.
    ///
    /// `checksum` works as in ``uploadAsset(data:filename:createdAt:modifiedAt:isFavorite:checksum:)``.
    public func uploadAsset(
        body: HTTPBody,
        filename: String,
        createdAt: Date,
        modifiedAt: Date? = nil,
        isFavorite: Bool = false,
        checksum: String? = nil
    ) async throws -> UploadResult {
        let dates = ImmichDateTranscoder()
        var parts: [Components.Schemas.AssetMediaCreateDto] = [
            .assetData(.init(payload: .init(body: body), filename: filename)),
            .fileCreatedAt(.init(payload: .init(body: HTTPBody(try dates.encode(createdAt))))),
            .fileModifiedAt(.init(payload: .init(body: HTTPBody(try dates.encode(modifiedAt ?? createdAt))))),
            .filename(.init(payload: .init(body: HTTPBody(filename)))),
        ]
        if isFavorite {
            parts.append(.isFavorite(.init(payload: .init(body: HTTPBody("true")))))
        }

        // A response the runtime can't decode fails after the middlewares, so redact here too.
        return try await SecretRedaction.redacting {
            let output = try await self.uploadAsset(
                headers: .init(xImmichChecksum: checksum),
                body: .multipartForm(.init(parts)))
            switch output {
            case .created(let created):
                let body = try created.body.json
                return UploadResult(id: body.id, isDuplicate: body.status == .duplicate)
            case .ok(let ok):
                let body = try ok.body.json
                return UploadResult(id: body.id, isDuplicate: body.status == .duplicate)
            case .undocumented(let status, _):
                throw ImmichError.unexpectedStatus(status, operation: "uploadAsset")
            }
        }
    }

    /// Uploads a file from disk, taking the dates from the file's attributes.
    ///
    /// The file is read in chunks while it's sent (see ``ImmichAPI/fileBody(at:chunkSize:)``), so large videos don't
    /// have to fit in memory. Whether the request itself streams depends on the transport: the default
    /// `URLSessionTransport` streams on Apple platforms, while on Linux it collects the whole request first. Symlinks
    /// are followed and the file name is taken from `fileURL`. Throws ``NotARegularFileError`` for a directory or
    /// other non-regular file, and ``FileChangedDuringUploadError`` if the file changes size during the upload.
    ///
    /// Before sending, it reads the file once to compute its SHA-1 and sends that as `x-immich-checksum`. If the
    /// server already has the file, it skips storing and processing it and answers with a duplicate
    /// (``UploadResult/isDuplicate``) of the existing asset. The file must not be edited during the call: if it
    /// changes between the checksum read and the upload, this throws ``FileChangedDuringUploadError``. Pass
    /// `sendChecksum: false` to skip the extra read, for example for a huge video you know is new; the server still
    /// spots duplicates itself after the upload.
    ///
    /// To set the file name or dates yourself, pass ``ImmichAPI/fileBody(at:chunkSize:)`` to
    /// ``uploadAsset(body:filename:createdAt:modifiedAt:isFavorite:checksum:)``.
    public func uploadAsset(
        fileURL: URL, isFavorite: Bool = false, sendChecksum: Bool = true
    ) async throws -> UploadResult {
        try await uploadAsset(fileURL: fileURL, isFavorite: isFavorite, sendChecksum: sendChecksum, progressHandler: nil)
    }

    /// Uploads a file from disk like ``uploadAsset(fileURL:isFavorite:sendChecksum:)``, and reports bytes sent.
    ///
    /// `progress` is called at most once per 1% of the file (and at least 256 KiB apart), plus once at the end with
    /// `bytesSent` equal to `totalBytes`. Values only go up. The checksum read isn't reported. Calls don't overlap,
    /// and none come after this returns or throws. Keep the callback quick: it can run on URLSession's delegate queue,
    /// where a slow callback holds up every request on the session. Where the numbers come from depends on the
    /// platform:
    ///
    /// - On Apple platforms, with the default transport (or any `URLSessionTransport` whose session uses
    ///   ``CredentialStrippingRedirectDelegate`` with a serial delegate queue, the default), progress follows the
    ///   request bytes URLSession reports as sent. Those include a few hundred bytes of multipart framing, so the
    ///   end call comes only once the server has accepted the upload. This needs the checksum (`sendChecksum`, on
    ///   by default) to find the request; without one, or while another upload of the same file runs, it counts file
    ///   reads as below.
    /// - Otherwise progress counts the file bytes handed to the transport as the body is read, and the end call
    ///   comes when the whole file has been read, even if the upload then fails. A transport that streams
    ///   (`URLSessionTransport` on Apple, AsyncHTTPClient) reads a little ahead of the network, by about the size
    ///   of its send buffers. `URLSessionTransport` on Linux and Android collects the whole request before sending
    ///   it, so there progress reaches the file size before the network transfer starts. If the transport reads the
    ///   body again (to resend it), progress pauses until it passes the last value.
    public func uploadAsset(
        fileURL: URL, isFavorite: Bool = false, sendChecksum: Bool = true,
        progress: @escaping @Sendable (UploadProgress) -> Void
    ) async throws -> UploadResult {
        try await uploadAsset(fileURL: fileURL, isFavorite: isFavorite, sendChecksum: sendChecksum, progressHandler: progress)
    }

    private func uploadAsset(
        fileURL: URL, isFavorite: Bool, sendChecksum: Bool, progressHandler: (@Sendable (UploadProgress) -> Void)?
    ) async throws -> UploadResult {
        let file = try UploadFile(fileURL)
        var checksum: String?
        if sendChecksum {
            checksum = try await ImmichAPI.sha1Checksum(for: file)
        }
        return try await uploadAsset(file: file, checksum: checksum, isFavorite: isFavorite, progress: progressHandler)
    }

    /// Uploads a file whose checksum, if any, was computed from `file`. With a checksum, the file must be unchanged
    /// since: same size isn't enough, because a file rewritten in place would go up under the old checksum and the
    /// server could drop it as a duplicate of the old content.
    func uploadAsset(
        file: UploadFile, checksum: String?, isFavorite: Bool,
        progress: (@Sendable (UploadProgress) -> Void)? = nil
    ) async throws -> UploadResult {
        if checksum != nil {
            try file.checkUnchanged()
        }
        // The transport can still read the body after the request has ended (on Apple a separate task writes it),
        // so progress is shut off before returning: no call comes after this one ends.
        let gate = progress.map { ProgressGate(total: file.size, checksum: checksum, handler: $0) }
        #if canImport(Darwin)
            if let gate { WireProgressRegistry.shared.register(gate) }
        #endif
        defer {
            #if canImport(Darwin)
                if let gate { WireProgressRegistry.shared.unregister(gate) }
            #endif
            gate?.close()
        }
        var report: (@Sendable (UploadProgress) -> Void)?
        if let gate { report = { gate.reportRead($0) } }
        let result = try await uploadAsset(
            body: ImmichAPI.fileBody(for: file, verify: checksum != nil, progress: report),
            filename: file.url.lastPathComponent,
            createdAt: file.created,
            modifiedAt: file.modified,
            isFavorite: isFavorite,
            checksum: checksum)
        gate?.finish()
        return result
    }
}

/// Passes one upload's progress on until closed. Its lock also makes `close` wait for a call in progress.
///
/// Progress comes from reading the file, unless the upload was linked to its URLSession task (Apple platforms, see
/// ``WireProgressRegistry``) and that task reported bytes sent. From the first such report on, reads are ignored.
/// Reported values only go up, and apart from the end they are at least a step (1% of the file, 256 KiB at least)
/// apart.
final class ProgressGate: @unchecked Sendable {
    private let lock = NSLock()
    private let handler: @Sendable (Client.UploadProgress) -> Void
    let total: Int64
    /// The checksum sent with the upload, used to find its URLSession task.
    let checksum: String?
    private let step: Int64
    private var closed = false
    private var linked = false
    private var wire = false
    /// The last `bytesSent` passed on, -1 before the first.
    private var last: Int64 = -1

    init(total: Int64, checksum: String?, handler: @escaping @Sendable (Client.UploadProgress) -> Void) {
        self.total = total
        self.checksum = checksum
        self.handler = handler
        step = Swift.max(total / 100, ProgressThrottle.minimumStep)
    }

    /// True once wire progress took over. For tests.
    var usesWire: Bool {
        lock.lock()
        defer { lock.unlock() }
        return wire
    }

    /// True once linked to a task. For tests.
    var isLinked: Bool {
        lock.lock()
        defer { lock.unlock() }
        return linked
    }

    /// Progress from reading the file, already throttled per read. Dropped once wire progress took over.
    func reportRead(_ progress: Client.UploadProgress) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, !wire, progress.bytesSent > last else { return }
        last = progress.bytesSent
        handler(progress)
    }

    /// Marks the upload as linked to its task, so ``reportWire(_:)`` counts. Reads still count until the first wire
    /// report, in case the task never reports.
    func link() {
        lock.lock()
        linked = true
        lock.unlock()
    }

    /// Request body bytes the system has sent. That includes the multipart framing, so the value is held below the
    /// file size: the end is reported by ``finish()`` once the server has answered.
    func reportWire(_ bodyBytesSent: Int64) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, linked else { return }
        wire = true
        let sent = Swift.min(bodyBytesSent, total - 1)
        guard sent > last, sent - Swift.max(last, 0) >= step else { return }
        last = sent
        handler(Client.UploadProgress(bytesSent: sent, totalBytes: total))
    }

    /// Reports the whole file, if that hasn't been reported yet. Called when the upload succeeded.
    func finish() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, last < total else { return }
        last = total
        handler(Client.UploadProgress(bytesSent: total, totalBytes: total))
    }

    func close() {
        lock.lock()
        closed = true
        lock.unlock()
    }
}

/// Errors thrown by the hand-written helpers.
public enum ImmichError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The server answered with a status the spec doesn't list for this operation.
    case unexpectedStatus(Int, operation: String)

    public var description: String {
        switch self {
        case .unexpectedStatus(let status, let operation):
            return "Immich returned HTTP \(status) for \(operation)"
        }
    }
}
