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

        let output = try await uploadAsset(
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
    public func uploadAsset(fileURL: URL, isFavorite: Bool = false, sendChecksum: Bool = true) async throws
        -> UploadResult
    {
        let file = try UploadFile(fileURL)
        var checksum: String?
        if sendChecksum {
            checksum = try await ImmichAPI.sha1Checksum(for: file)
        }
        return try await uploadAsset(file: file, checksum: checksum, isFavorite: isFavorite)
    }

    /// Uploads a file whose checksum, if any, was computed from `file`. With a checksum, the file must be unchanged
    /// since: same size isn't enough, because a file rewritten in place would go up under the old checksum and the
    /// server could drop it as a duplicate of the old content.
    func uploadAsset(file: UploadFile, checksum: String?, isFavorite: Bool) async throws -> UploadResult {
        if checksum != nil {
            try file.checkUnchanged()
        }
        return try await uploadAsset(
            body: ImmichAPI.fileBody(for: file, verify: checksum != nil),
            filename: file.url.lastPathComponent,
            createdAt: file.created,
            modifiedAt: file.modified,
            isFavorite: isFavorite,
            checksum: checksum)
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
