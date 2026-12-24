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
    public func uploadAsset(
        data: Data,
        filename: String,
        createdAt: Date,
        modifiedAt: Date? = nil,
        isFavorite: Bool = false
    ) async throws -> UploadResult {
        try await uploadAsset(
            body: HTTPBody(data), filename: filename, createdAt: createdAt, modifiedAt: modifiedAt,
            isFavorite: isFavorite)
    }

    /// Uploads a photo or video from an `HTTPBody`, so large files can be streamed instead of loaded into memory.
    public func uploadAsset(
        body: HTTPBody,
        filename: String,
        createdAt: Date,
        modifiedAt: Date? = nil,
        isFavorite: Bool = false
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

        let output = try await uploadAsset(body: .multipartForm(.init(parts)))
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

    /// Uploads a file from disk, taking the dates from the file's attributes. Reads the whole file into memory; for
    /// large videos, pass a streaming `HTTPBody` to `uploadAsset(body:filename:createdAt:modifiedAt:isFavorite:)`.
    public func uploadAsset(fileURL: URL, isFavorite: Bool = false) async throws -> UploadResult {
        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let modified = attributes[.modificationDate] as? Date ?? Date()
        let created = attributes[.creationDate] as? Date ?? modified
        return try await uploadAsset(
            data: try Data(contentsOf: fileURL),
            filename: fileURL.lastPathComponent,
            createdAt: created,
            modifiedAt: modified,
            isFavorite: isFavorite)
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
