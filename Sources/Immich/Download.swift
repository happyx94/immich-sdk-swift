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
        let output = try await viewAsset(path: .init(id: id), query: .init(edited: edited, size: size))
        switch output {
        case .ok(let ok):
            return try await Data(collecting: try ok.body.any, upTo: maxBytes)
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
    /// into memory first; to stream there, pass an AsyncHTTPClient transport.
    ///
    /// - Parameters:
    ///   - id: The asset ID.
    ///   - destination: The file URL to write to. Its directory must exist.
    ///   - edited: Whether to get the edited version, if the asset has edits. The server's default is used if nil.
    /// - Returns: The number of bytes written.
    @discardableResult
    public func downloadAsset(id: String, to destination: URL, edited: Bool? = nil) async throws -> Int64 {
        let output = try await downloadAsset(path: .init(id: id), query: .init(edited: edited))
        let body: HTTPBody
        switch output {
        case .ok(let ok):
            body = try ok.body.any
        case .undocumented(let status, _):
            throw ImmichError.unexpectedStatus(status, operation: "downloadAsset")
        }
        return try await FileDownload.write(body, to: destination)
    }
}

enum FileDownload {
    static func write(_ body: HTTPBody, to destination: URL) async throws -> Int64 {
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
        return written
    }
}

/// Thrown by ``Client/downloadAsset(id:to:edited:)`` when the server announced a length and the body ended before it.
public struct IncompleteDownloadError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The `Content-Length` the server sent.
    public var expected: Int64
    /// The bytes actually received.
    public var received: Int64

    public var description: String {
        "Download ended after \(received) of \(expected) bytes"
    }
}
