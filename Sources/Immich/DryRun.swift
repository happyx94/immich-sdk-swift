import Foundation

extension Client {
    /// What a dry run found for one file, from
    /// ``dryRunUploadMissing(fileURLs:batchSize:onResult:)`` or
    /// ``dryRunUploadDirectory(at:options:batchSize:onResult:)``.
    public struct UploadDryRunResult: Sendable {
        /// The outcome for one file.
        public enum Outcome: Sendable {
            /// The server would take the file, so a real run would send it. Identical files in one call all read
            /// `wouldUpload`, although a real run sends one and reports the others as already on the server.
            case wouldUpload
            /// The server already has a file with the same checksum. `id` is the existing asset; `isTrashed` is true
            /// if it's in the trash.
            case alreadyOnServer(id: String, isTrashed: Bool)
            /// The file couldn't be read or checked, or the server rejected it (``UploadRejectedError``).
            case failed(any Error)
        }

        /// The file URL as passed in.
        public var fileURL: URL
        /// The file's SHA-1, hex encoded, or nil if the file couldn't be read.
        public var checksum: String?
        /// What a real run would do with the file.
        public var outcome: Outcome

        public init(fileURL: URL, checksum: String?, outcome: Outcome) {
            self.fileURL = fileURL
            self.checksum = checksum
            self.outcome = outcome
        }
    }

    /// Shows what ``uploadMissing(fileURLs:isFavorite:batchSize:maxConcurrentUploads:onResult:)`` would do without
    /// sending any file.
    ///
    /// Files are hashed and checked with `checkBulkUpload` in batches, exactly as in a real run, but nothing is
    /// uploaded. Files a real run would send read ``UploadDryRunResult/Outcome/wouldUpload``; files the server has
    /// and files that fail are reported as in a real run. Cancelling works the same way too.
    ///
    /// - Parameters:
    ///   - fileURLs: Regular files on disk. Symlinks are followed.
    ///   - batchSize: Files hashed and checked per `checkBulkUpload` request. Must be greater than zero.
    ///   - onResult: Called once per file. Calls don't overlap, and every result of a batch comes before any result of
    ///     the next one.
    /// - Returns: One result per file, in the order of `fileURLs`.
    public func dryRunUploadMissing(
        fileURLs: [URL],
        batchSize: Int = 500,
        onResult: (@Sendable (UploadDryRunResult) -> Void)? = nil
    ) async -> [UploadDryRunResult] {
        await dryRunUploadMissing(
            fileURLs: fileURLs, batchSize: batchSize, onResult: onResult,
            hash: { try await ImmichAPI.sha1Checksum(for: $0) })
    }

    /// Shows what ``uploadDirectory(at:options:isFavorite:batchSize:maxConcurrentUploads:onResult:onProgress:)``
    /// would do without sending any file: picks files with ``ImmichAPI/findFiles(in:options:)`` and passes them to
    /// ``dryRunUploadMissing(fileURLs:batchSize:onResult:)``.
    ///
    /// The walk works as in `uploadDirectory`: if it fails its error is thrown and nothing is checked, and if the task
    /// is cancelled by the time it ends this throws `CancellationError`.
    ///
    /// - Parameters:
    ///   - directory: The directory to walk.
    ///   - options: Which files to pick. The defaults pick the media files directly in the directory.
    ///   - batchSize: Files hashed and checked per `checkBulkUpload` request. Must be greater than zero.
    ///   - onResult: Called once per file, as in ``dryRunUploadMissing(fileURLs:batchSize:onResult:)``.
    public func dryRunUploadDirectory(
        at directory: URL,
        options: ImmichAPI.WalkOptions = .init(),
        batchSize: Int = 500,
        onResult: (@Sendable (UploadDryRunResult) -> Void)? = nil
    ) async throws -> [UploadDryRunResult] {
        let files = try ImmichAPI.findFiles(in: directory, options: options)
        try Task.checkCancellation()
        return await dryRunUploadMissing(fileURLs: files, batchSize: batchSize, onResult: onResult)
    }

    /// Internal for tests, like the `hash` overload of `uploadMissing`.
    func dryRunUploadMissing(
        fileURLs: [URL],
        batchSize: Int,
        onResult: (@Sendable (UploadDryRunResult) -> Void)?,
        hash: @escaping @Sendable (UploadFile) async throws -> String
    ) async -> [UploadDryRunResult] {
        var forward: (@Sendable (UploadMissingResult) -> Void)?
        if let onResult {
            forward = { @Sendable result in onResult(UploadDryRunResult(result)) }
        }
        let results = await uploadMissing(
            fileURLs: fileURLs, isFavorite: false, batchSize: batchSize, maxConcurrentUploads: 1,
            onResult: forward, onProgress: nil, dryRun: true, hash: hash)
        return results.map { UploadDryRunResult($0) }
    }
}

/// Stands in for "would upload" inside the shared upload code during a dry run. Never reaches callers.
struct WouldUploadMarker: Error {}

extension Client.UploadDryRunResult {
    fileprivate init(_ result: Client.UploadMissingResult) {
        let outcome: Outcome
        switch result.outcome {
        case .failed(let error) where error is WouldUploadMarker: outcome = .wouldUpload
        case .failed(let error): outcome = .failed(error)
        case .alreadyOnServer(let id, let isTrashed): outcome = .alreadyOnServer(id: id, isTrashed: isTrashed)
        case .uploaded:
            assertionFailure("a dry run uploaded a file")
            outcome = .wouldUpload
        }
        self.init(fileURL: result.fileURL, checksum: result.checksum, outcome: outcome)
    }
}
