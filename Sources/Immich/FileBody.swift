import Foundation
import OpenAPIRuntime

extension ImmichAPI {
    /// Returns a body that reads a file from disk in chunks while it's sent, instead of loading it into memory.
    ///
    /// Symlinks are followed. The file is opened again each time the body is read, so a transport can resend it. It
    /// must stay the same size until the upload finishes: if it gets shorter or longer, reading throws
    /// ``FileChangedDuringUploadError`` instead of sending a cut-off or partial file.
    ///
    /// - Parameters:
    ///   - fileURL: A regular file on disk. Anything else throws ``NotARegularFileError``.
    ///   - chunkSize: Bytes read per chunk. Must be greater than zero. Defaults to 256 KiB.
    public static func fileBody(at fileURL: URL, chunkSize: Int = 256 * 1024) throws -> HTTPBody {
        fileBody(for: try UploadFile(fileURL), chunkSize: chunkSize)
    }

    /// With `verify`, each read of the body also checks at the end that the path still points at the same file, with
    /// the same modification date, as `file`. That catches a file replaced by rename after `file` was read.
    ///
    /// `progress`, if set, is called as the body is read, as described for
    /// ``Client/uploadAsset(fileURL:isFavorite:sendChecksum:)``.
    static func fileBody(
        for file: UploadFile, verify: Bool = false, chunkSize: Int = 256 * 1024,
        progress: (@Sendable (Client.UploadProgress) -> Void)? = nil
    ) -> HTTPBody {
        precondition(chunkSize > 0, "chunkSize must be greater than zero")
        return HTTPBody(
            FileChunks(
                url: file.url, size: file.size, chunkSize: chunkSize, expected: verify ? file : nil,
                progress: progress),
            length: .known(file.size),
            iterationBehavior: .multiple)
    }
}

/// A regular file to upload, with its attributes read once. Symlinks are followed for the attributes; reads go through
/// the URL as given, which the system follows too.
struct UploadFile {
    let url: URL
    let size: Int64
    let created: Date
    let modified: Date
    /// The inode, where the platform reports one, to spot a file replaced by rename.
    let fileNumber: UInt64?

    init(_ fileURL: URL) throws {
        // attributesOfItem doesn't follow symlinks, so resolve them first.
        let resolved = fileURL.resolvingSymlinksInPath()
        let attributes = try FileManager.default.attributesOfItem(atPath: resolved.path)
        guard (attributes[.type] as? FileAttributeType) == .typeRegular else {
            throw NotARegularFileError(path: fileURL.path)
        }
        guard let size = (attributes[.size] as? NSNumber)?.int64Value else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: fileURL.path])
        }
        url = fileURL
        self.size = size
        modified = attributes[.modificationDate] as? Date ?? Date()
        created = attributes[.creationDate] as? Date ?? modified
        fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    /// Throws ``FileChangedDuringUploadError`` if the file's size, modification date or inode differ from when this
    /// was read.
    func checkUnchanged() throws {
        let now = try UploadFile(url)
        guard now.size == size, now.modified == modified, now.fileNumber == fileNumber else {
            throw FileChangedDuringUploadError(path: url.path, expected: size)
        }
    }
}

/// Thrown when an upload is given a directory, device, FIFO or anything else that isn't a regular file.
public struct NotARegularFileError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The path that was passed in.
    public var path: String

    public var description: String {
        "\(path) is not a regular file"
    }
}

/// Thrown while uploading from a file that changed after the upload started: its size changed while it was read, or
/// it was edited or replaced between the checksum read and the upload.
public struct FileChangedDuringUploadError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The path that was passed in.
    public var path: String
    /// The size when the upload started.
    public var expected: Int64

    public var description: String {
        "\(path) changed while being read for upload (expected \(expected) bytes)"
    }
}

/// Reads a file in chunks. Each iterator opens its own handle, so the sequence can be read more than once.
///
/// Reads block the calling thread. That's fine at the default 256 KiB chunk size; much smaller chunks would cost
/// more syscalls, much larger ones would hold a cooperative thread longer.
struct FileChunks: AsyncSequence, Sendable {
    typealias Element = ArraySlice<UInt8>

    let url: URL
    let size: Int64
    let chunkSize: Int
    /// If set, checked with ``UploadFile/checkUnchanged()`` once the whole file has been read.
    var expected: UploadFile?
    /// If set, gets the bytes read so far, throttled by ``ProgressThrottle``. Each iterator counts from zero.
    var progress: (@Sendable (Client.UploadProgress) -> Void)?

    func makeAsyncIterator() -> Iterator {
        Iterator(url: url, size: size, chunkSize: chunkSize, expected: expected, progress: progress)
    }

    final class Iterator: AsyncIteratorProtocol {
        private let url: URL
        private let size: Int64
        private let chunkSize: Int
        private let expected: UploadFile?
        private let progress: (@Sendable (Client.UploadProgress) -> Void)?
        private var throttle: ProgressThrottle
        private var handle: FileHandle?
        private var remaining: Int64
        private var finished = false

        init(
            url: URL, size: Int64, chunkSize: Int, expected: UploadFile?,
            progress: (@Sendable (Client.UploadProgress) -> Void)?
        ) {
            self.url = url
            self.size = size
            self.chunkSize = chunkSize
            self.expected = expected
            self.progress = progress
            self.throttle = ProgressThrottle(total: size)
            self.remaining = size
        }

        private func report(_ count: Int) {
            guard let progress, let sent = throttle.add(Int64(count)) else { return }
            progress(Client.UploadProgress(bytesSent: sent, totalBytes: size))
        }

        deinit {
            try? handle?.close()
        }

        func next() async throws -> ArraySlice<UInt8>? {
            if finished { return nil }
            try Task.checkCancellation()
            if handle == nil {
                handle = try FileHandle(forReadingFrom: url)
            }
            guard let handle else { return nil }

            if remaining == 0 {
                // A file that grew would otherwise go up cut short at the old size.
                let extra = try handle.read(upToCount: 1)
                if let extra, !extra.isEmpty {
                    throw changed()
                }
                finished = true
                self.handle = nil
                try handle.close()
                try expected?.checkUnchanged()
                report(0)  // an empty file gets its one call here
                return nil
            }

            let count = Int(Swift.min(Int64(chunkSize), remaining))
            guard let data = try handle.read(upToCount: count), !data.isEmpty else {
                throw changed()
            }
            remaining -= Int64(data.count)
            report(data.count)
            return ArraySlice(data)
        }

        /// Closes the handle without letting a close error hide the size change.
        private func changed() -> FileChangedDuringUploadError {
            finished = true
            try? handle?.close()
            handle = nil
            return FileChangedDuringUploadError(path: url.path, expected: size)
        }
    }
}

/// Decides when to report progress for one read of a file: at most once per 1% of it (and at least 256 KiB apart),
/// plus once when the whole file has been read.
struct ProgressThrottle: Sendable {
    static let minimumStep: Int64 = 256 * 1024

    let total: Int64
    let step: Int64
    private(set) var sent: Int64 = 0
    /// `sent` at the last report, -1 before the first.
    private var last: Int64 = -1

    init(total: Int64) {
        self.total = total
        step = Swift.max(total / 100, Self.minimumStep)
    }

    /// Adds `count` bytes and returns the total to report, or nil if it's too soon.
    mutating func add(_ count: Int64) -> Int64? {
        sent += count
        guard sent != last, sent == total || sent - Swift.max(last, 0) >= step else { return nil }
        last = sent
        return sent
    }
}
