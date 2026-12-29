import Foundation
import OpenAPIRuntime

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

extension Client {
    /// What happened to one file in ``uploadMissing(fileURLs:isFavorite:batchSize:maxConcurrentUploads:onResult:)``.
    public struct UploadMissingResult: Sendable {
        /// The outcome for one file.
        public enum Outcome: Sendable {
            /// The file was sent and stored as a new asset with this ID.
            case uploaded(id: String)
            /// The server already had a file with the same checksum, so this one wasn't sent. `id` is the existing
            /// asset; `isTrashed` is true if it's in the trash. If the server only spotted the duplicate during the
            /// upload (someone uploaded the same file after the check), `isTrashed` is always false.
            case alreadyOnServer(id: String, isTrashed: Bool)
            /// The file couldn't be read, checked or uploaded.
            case failed(any Error)
        }

        /// The file URL as passed in.
        public var fileURL: URL
        /// The file's SHA-1, hex encoded, or nil if the file couldn't be read.
        public var checksum: String?
        /// What happened to the file.
        public var outcome: Outcome

        public init(fileURL: URL, checksum: String?, outcome: Outcome) {
            self.fileURL = fileURL
            self.checksum = checksum
            self.outcome = outcome
        }
    }

    /// A progress update from
    /// ``uploadMissing(fileURLs:isFavorite:batchSize:maxConcurrentUploads:onResult:onProgress:)``.
    public struct UploadMissingProgress: Sendable, Hashable {
        /// The file being sent, as passed in.
        public var fileURL: URL
        /// That file's progress. It starts again from zero when another copy with the same contents is sent after
        /// this one failed.
        public var file: UploadProgress
        /// Bytes sent so far for every file in this call that is being sent or was sent. The bytes of an upload that
        /// failed are taken out again, so this can go down.
        public var allBytesSent: Int64
        /// The total size of the files to send that are known so far. It grows as each batch is checked, and goes
        /// down when a file fails for good.
        public var allBytesQueued: Int64

        public init(fileURL: URL, file: UploadProgress, allBytesSent: Int64, allBytesQueued: Int64) {
            self.fileURL = fileURL
            self.file = file
            self.allBytesSent = allBytesSent
            self.allBytesQueued = allBytesQueued
        }
    }

    /// Uploads the files the server doesn't have yet and skips the rest without sending them.
    ///
    /// Works in batches of `batchSize`: it reads each file once to compute its SHA-1, asks the server which of those
    /// checksums it already has with one `checkBulkUpload` request, then uploads only the missing files, at most
    /// `maxConcurrentUploads` at a time. While one batch is being checked and uploaded, the next batch is hashed, so
    /// disk and network work overlap; at most two batches are held at once, and files are read in chunks, so memory
    /// stays bounded. Files the server has are never sent, which is what makes this cheaper than calling
    /// ``uploadAsset(fileURL:isFavorite:sendChecksum:)`` on each one. Identical files in the same batch are sent once;
    /// the others report ``UploadMissingResult/Outcome/alreadyOnServer(id:isTrashed:)`` with that asset's ID.
    ///
    /// Each upload works like ``uploadAsset(fileURL:isFavorite:sendChecksum:)``: dates come from the file's
    /// attributes, and a file that was edited or replaced after it was hashed fails with
    /// ``FileChangedDuringUploadError`` instead of going up under the wrong checksum. A problem with one file doesn't
    /// stop the others.
    ///
    /// Cancelling the task stops hashing, sends no further checks and cancels the requests in flight. Files not
    /// finished by then fail with `CancellationError`, as can a file whose read failed just as the task was cancelled.
    ///
    /// - Parameters:
    ///   - fileURLs: Regular files on disk. Symlinks are followed.
    ///   - isFavorite: Marks uploaded assets as favorites.
    ///   - batchSize: Files hashed and checked per `checkBulkUpload` request. Must be greater than zero.
    ///   - maxConcurrentUploads: Uploads running at the same time. Must be greater than zero.
    ///   - onResult: Called once per file, for progress. Calls don't overlap, and every result of a batch comes
    ///     before any result of the next one. Within a batch, files that are skipped, rejected or couldn't be read come
    ///     first, then uploads as they finish.
    /// - Returns: One result per file, in the order of `fileURLs`.
    public func uploadMissing(
        fileURLs: [URL],
        isFavorite: Bool = false,
        batchSize: Int = 500,
        maxConcurrentUploads: Int = 2,
        onResult: (@Sendable (UploadMissingResult) -> Void)? = nil
    ) async -> [UploadMissingResult] {
        await uploadMissing(
            fileURLs: fileURLs, isFavorite: isFavorite, batchSize: batchSize,
            maxConcurrentUploads: maxConcurrentUploads, onResult: onResult, onProgress: nil,
            hash: { try await ImmichAPI.sha1Checksum(for: $0) })
    }

    /// Uploads the files the server doesn't have yet, like
    /// ``uploadMissing(fileURLs:isFavorite:batchSize:maxConcurrentUploads:onResult:)``, and reports bytes sent.
    ///
    /// `onProgress` is called as files are sent: for each upload at most once per 1% of the file (and at least
    /// 256 KiB apart), plus once at the end. Each update also has running totals for the whole call. Bytes are
    /// counted as ``uploadAsset(fileURL:isFavorite:sendChecksum:progress:)`` does: on Apple platforms with the
    /// default transport they follow the network, on Linux and Android they track reading the file. Calls don't
    /// overlap each other or `onResult` calls, so keep both quick: a slow callback holds up the uploads, and on Apple
    /// platforms other requests on the same URLSession too. A file's progress calls all come before its result, and
    /// none come after this returns. Pass `onResult: nil` if you only want progress.
    public func uploadMissing(
        fileURLs: [URL],
        isFavorite: Bool = false,
        batchSize: Int = 500,
        maxConcurrentUploads: Int = 2,
        onResult: (@Sendable (UploadMissingResult) -> Void)?,
        onProgress: @escaping @Sendable (UploadMissingProgress) -> Void
    ) async -> [UploadMissingResult] {
        await uploadMissing(
            fileURLs: fileURLs, isFavorite: isFavorite, batchSize: batchSize,
            maxConcurrentUploads: maxConcurrentUploads, onResult: onResult, onProgress: onProgress,
            hash: { try await ImmichAPI.sha1Checksum(for: $0) })
    }

    /// Internal for tests: `hash` lets them see when files are hashed. Library code uses the public overload.
    func uploadMissing(
        fileURLs: [URL],
        isFavorite: Bool,
        batchSize: Int,
        maxConcurrentUploads: Int,
        onResult: (@Sendable (UploadMissingResult) -> Void)?,
        onProgress: (@Sendable (UploadMissingProgress) -> Void)? = nil,
        dryRun: Bool = false,
        hash: @escaping @Sendable (UploadFile) async throws -> String
    ) async -> [UploadMissingResult] {
        precondition(batchSize > 0, "batchSize must be greater than zero")
        precondition(maxConcurrentUploads > 0, "maxConcurrentUploads must be greater than zero")

        let tracker = onProgress.map { UploadProgressTracker(onProgress: $0) }
        var results = [UploadMissingResult?](repeating: nil, count: fileURLs.count)
        func record(_ index: Int, _ result: UploadMissingResult) {
            results[index] = result
            guard let onResult else { return }
            if let tracker {
                tracker.withLock { onResult(result) }
            } else {
                onResult(result)
            }
        }

        let ranges = stride(from: 0, to: fileURLs.count, by: batchSize).map {
            $0..<Swift.min($0 + batchSize, fileURLs.count)
        }
        if !ranges.isEmpty {
            var hashed = await Self.hashBatch(fileURLs, range: ranges[0], hash: hash)
            for position in ranges.indices {
                if Task.isCancelled { break }
                guard position + 1 < ranges.count else {
                    await uploadMissingBatch(
                        hashed, fileURLs: fileURLs, isFavorite: isFavorite,
                        maxConcurrentUploads: maxConcurrentUploads, tracker: tracker, dryRun: dryRun,
                        onResult: { record($0, $1) })
                    break
                }
                // Hash the next batch while this one is checked and uploaded. Cancelling the task cancels both.
                async let next = Self.hashBatch(fileURLs, range: ranges[position + 1], hash: hash)
                await uploadMissingBatch(
                    hashed, fileURLs: fileURLs, isFavorite: isFavorite, maxConcurrentUploads: maxConcurrentUploads,
                    tracker: tracker, dryRun: dryRun, onResult: { record($0, $1) })
                hashed = await next
            }
        }

        return results.enumerated().map { index, result in
            result ?? UploadMissingResult(fileURL: fileURLs[index], checksum: nil, outcome: .failed(CancellationError()))
        }
    }

    private struct HashedFile: Sendable {
        var index: Int
        var file: UploadFile
        var checksum: String
    }

    /// One batch after hashing. Files with the same checksum form one group, in input order.
    private struct HashedBatch: Sendable {
        var groups: [String: [HashedFile]] = [:]
        var order: [String] = []
        /// Files that couldn't be read or hashed.
        var failures: [Failure] = []
        /// Set if hashing stopped early because the task was cancelled; the batch is then not used.
        var cancelled = false

        struct Failure: Sendable {
            var index: Int
            var error: any Error
        }
    }

    private static func hashBatch(
        _ fileURLs: [URL], range: Range<Int>, hash: @Sendable (UploadFile) async throws -> String
    ) async -> HashedBatch {
        var batch = HashedBatch()
        for index in range {
            if Task.isCancelled {
                batch.cancelled = true
                return batch
            }
            do {
                let file = try UploadFile(fileURLs[index])
                let checksum = try await hash(file)
                if batch.groups[checksum] == nil { batch.order.append(checksum) }
                batch.groups[checksum, default: []].append(HashedFile(index: index, file: file, checksum: checksum))
            } catch {
                if Task.isCancelled {
                    batch.cancelled = true
                    return batch
                }
                batch.failures.append(.init(index: index, error: error))
            }
        }
        return batch
    }

    /// Checks and uploads one hashed batch, handing results to `onResult` as they come in. Files left unfinished by
    /// cancellation get no result here; the caller fills them in.
    private func uploadMissingBatch(
        _ batch: HashedBatch,
        fileURLs: [URL],
        isFavorite: Bool,
        maxConcurrentUploads: Int,
        tracker: UploadProgressTracker?,
        dryRun: Bool,
        onResult: (Int, UploadMissingResult) -> Void
    ) async {
        if batch.cancelled || Task.isCancelled { return }
        func failed(_ index: Int, _ checksum: String?, _ error: any Error) {
            onResult(index, UploadMissingResult(fileURL: fileURLs[index], checksum: checksum, outcome: .failed(error)))
        }
        for failure in batch.failures { failed(failure.index, nil, failure.error) }
        let groups = batch.groups, order = batch.order
        if order.isEmpty { return }
        // Check. The checksum doubles as the item ID, since it's unique within the request.
        let answers: [String: Components.Schemas.AssetBulkUploadCheckResult]
        do {
            answers = try await SecretRedaction.redacting {
                let output = try await self.checkBulkUpload(
                    body: .json(.init(assets: order.map { .init(checksum: $0, id: $0) })))
                switch output {
                case .ok(let ok):
                    return Dictionary(
                        try ok.body.json.results.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                case .undocumented(let status, _):
                    throw ImmichError.unexpectedStatus(status, operation: "checkBulkUpload")
                }
            }
        } catch {
            if Task.isCancelled { return }
            for checksum in order {
                for hashed in groups[checksum, default: []] { failed(hashed.index, checksum, error) }
            }
            return
        }

        var toUpload: [[HashedFile]] = []
        for checksum in order {
            let group = groups[checksum, default: []]
            guard let answer = answers[checksum] else {
                for hashed in group {
                    failed(hashed.index, checksum, UploadRejectedError(path: hashed.file.url.path, reason: "no result"))
                }
                continue
            }
            switch (answer.action, answer.reason, answer.assetId) {
            case (.accept, _, _):
                toUpload.append(group)
            case (.reject, .duplicate, let id?):
                for hashed in group {
                    onResult(
                        hashed.index,
                        UploadMissingResult(
                            fileURL: fileURLs[hashed.index], checksum: checksum,
                            outcome: .alreadyOnServer(id: id, isTrashed: answer.isTrashed ?? false)))
                }
            case (.reject, let reason, _):
                for hashed in group {
                    failed(
                        hashed.index, checksum,
                        UploadRejectedError(path: hashed.file.url.path, reason: reason?.rawValue ?? "rejected"))
                }
            }
        }

        if dryRun {
            // Every copy reads as a would-be upload, although a real run sends one per checksum.
            for group in toUpload {
                for hashed in group {
                    onResult(
                        hashed.index,
                        UploadMissingResult(
                            fileURL: fileURLs[hashed.index], checksum: hashed.checksum,
                            outcome: .failed(WouldUploadMarker())))
                }
            }
            return
        }

        // One upload per group, so each group's size counts once.
        tracker?.queue(toUpload.reduce(0) { $0 + $1[0].file.size })

        // Upload, a limited number of groups at a time. Results are recorded here, so onResult calls don't overlap.
        await withTaskGroup(of: [(Int, UploadMissingResult)].self) { taskGroup in
            var pending = toUpload.makeIterator()
            func addNext() -> Bool {
                guard !Task.isCancelled, let group = pending.next() else { return false }
                taskGroup.addTask {
                    await uploadGroup(group, fileURLs: fileURLs, isFavorite: isFavorite, tracker: tracker)
                }
                return true
            }
            var started = 0
            while started < maxConcurrentUploads, addNext() { started += 1 }
            while let finished = await taskGroup.next() {
                for (index, result) in finished {
                    if Task.isCancelled, case .failed(let error) = result.outcome, Self.isCancellation(error) {
                        continue  // filled in by the caller with the other unfinished files
                    }
                    onResult(index, result)
                }
                _ = addNext()
            }
            // Groups that never started (cancelled) won't be sent.
            if let tracker {
                var left: Int64 = 0
                while let group = pending.next() { left += group[0].file.size }
                tracker.queue(-left)
            }
        }
    }

    /// Uploads the first file of a group of identical files and reports the others as already on the server. If a
    /// copy can't be read or changed since it was hashed, the next copy is tried. Any other error fails the group,
    /// since sending the same bytes again would most likely fail the same way.
    ///
    /// For progress, the group counts as one file of the first copy's size: it's taken out of the queued total only
    /// when no copy got through.
    private func uploadGroup(
        _ group: [HashedFile], fileURLs: [URL], isFavorite: Bool, tracker: UploadProgressTracker?
    ) async -> [(Int, UploadMissingResult)] {
        var results: [(Int, UploadMissingResult)] = []
        var sent = false
        defer { if !sent { tracker?.queue(-group[0].file.size) } }
        for (position, hashed) in group.enumerated() {
            let url = fileURLs[hashed.index]
            if Task.isCancelled {
                for rest in group[position...] {
                    results.append(
                        (rest.index, UploadMissingResult(
                            fileURL: fileURLs[rest.index], checksum: rest.checksum, outcome: .failed(CancellationError()))))
                }
                return results
            }
            let attempt = tracker?.attempt(url)
            var report: (@Sendable (UploadProgress) -> Void)?
            if let attempt { report = { attempt.report($0) } }
            do {
                let uploaded = try await uploadAsset(
                    file: hashed.file, checksum: hashed.checksum, isFavorite: isFavorite, progress: report)
                sent = true
                // A duplicate here means someone else uploaded the same file after the check.
                let outcome: UploadMissingResult.Outcome =
                    uploaded.isDuplicate
                    ? .alreadyOnServer(id: uploaded.id, isTrashed: false) : .uploaded(id: uploaded.id)
                results.append((hashed.index, UploadMissingResult(fileURL: url, checksum: hashed.checksum, outcome: outcome)))
                for rest in group[(position + 1)...] {
                    results.append(
                        (rest.index, UploadMissingResult(
                            fileURL: fileURLs[rest.index], checksum: rest.checksum,
                            outcome: .alreadyOnServer(id: uploaded.id, isTrashed: false))))
                }
                return results
            } catch {
                attempt?.undo()
                results.append((hashed.index, UploadMissingResult(fileURL: url, checksum: hashed.checksum, outcome: .failed(error))))
                if !Self.isLocalFileError(error) {
                    for rest in group[(position + 1)...] {
                        results.append(
                            (rest.index, UploadMissingResult(
                                fileURL: fileURLs[rest.index], checksum: rest.checksum, outcome: .failed(error))))
                    }
                    return results
                }
            }
        }
        return results
    }

    /// Whether the error is about this copy of the file (gone, unreadable, changed) rather than the server or network.
    private static func isLocalFileError(_ error: any Error) -> Bool {
        switch error {
        case let clientError as ClientError: return isLocalFileError(clientError.underlyingError)
        case is FileChangedDuringUploadError, is NotARegularFileError: return true
        default:
            let domain = (error as NSError).domain
            return domain == NSCocoaErrorDomain || domain == NSPOSIXErrorDomain
        }
    }

    private static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        if let clientError = error as? ClientError { return isCancellation(clientError.underlyingError) }
        return false
    }
}

/// Adds up progress across the uploads of one `uploadMissing` call. Its lock also serializes `onResult`, so the two
/// callbacks never overlap.
final class UploadProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let onProgress: @Sendable (Client.UploadMissingProgress) -> Void
    private var sent: Int64 = 0
    private var queued: Int64 = 0

    init(onProgress: @escaping @Sendable (Client.UploadMissingProgress) -> Void) {
        self.onProgress = onProgress
    }

    /// Runs `body` under the lock. NSLock isn't re-entrant, so `body` must not call back into the tracker.
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Adds `bytes` to the queued total.
    func queue(_ bytes: Int64) {
        withLock { queued += bytes }
    }

    /// One upload of one file. `report` goes to the upload; `undo` takes its bytes out of the sent total if it failed,
    /// and drops any report after it.
    final class Attempt: @unchecked Sendable {
        fileprivate let tracker: UploadProgressTracker
        fileprivate let fileURL: URL
        /// Bytes of this attempt in the sent total. Guarded by the tracker's lock.
        fileprivate var counted: Int64 = 0
        /// Set by `undo`, after which reports are dropped. Guarded by the tracker's lock.
        fileprivate var undone = false

        fileprivate init(tracker: UploadProgressTracker, fileURL: URL) {
            self.tracker = tracker
            self.fileURL = fileURL
        }

        func report(_ progress: Client.UploadProgress) {
            tracker.withLock {
                if undone { return }
                tracker.sent += progress.bytesSent - counted
                counted = progress.bytesSent
                tracker.onProgress(
                    .init(fileURL: fileURL, file: progress, allBytesSent: tracker.sent, allBytesQueued: tracker.queued))
            }
        }

        func undo() {
            tracker.withLock {
                tracker.sent -= counted
                counted = 0
                undone = true
            }
        }
    }

    func attempt(_ fileURL: URL) -> Attempt {
        Attempt(tracker: self, fileURL: fileURL)
    }
}

/// Thrown for a file that `checkBulkUpload` rejected for a reason other than being a duplicate, or left out of its
/// answer.
public struct UploadRejectedError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The file's path.
    public var path: String
    /// The server's reason, such as `unsupported-format`, or `no result` if the server didn't answer for this file.
    public var reason: String

    public var description: String {
        "Immich rejected \(path) in the upload check: \(reason)"
    }
}
