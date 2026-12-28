import Foundation
import HTTPTypes
import OpenAPIRuntime
import XCTest

@testable import Immich

/// Records progress and result callbacks in call order and notes if two of them overlap.
final class ProgressLog: @unchecked Sendable {
    enum Event {
        case progress(Client.UploadMissingProgress)
        case result(Client.UploadMissingResult)
    }

    private let lock = NSLock()
    private var busy = false
    private var overlapped = false
    private var log: [Event] = []

    private func enter() {
        lock.lock()
        if busy { overlapped = true }
        busy = true
        lock.unlock()
    }

    private func leave(_ event: Event) {
        lock.lock()
        log.append(event)
        busy = false
        lock.unlock()
    }

    func progress(_ progress: Client.UploadMissingProgress) {
        enter()
        leave(.progress(progress))
    }

    func result(_ result: Client.UploadMissingResult) {
        enter()
        leave(.result(result))
    }

    var events: [Event] {
        lock.lock()
        defer { lock.unlock() }
        return log
    }

    var didOverlap: Bool {
        lock.lock()
        defer { lock.unlock() }
        return overlapped
    }

    func perFile(_ url: URL) -> [Client.UploadProgress] {
        events.compactMap {
            if case .progress(let p) = $0, p.fileURL == url { return p.file }
            return nil
        }
    }

    var last: Client.UploadMissingProgress? {
        for event in events.reversed() {
            if case .progress(let p) = event { return p }
        }
        return nil
    }
}

/// Collects `UploadProgress` values from a single upload.
final class ProgressCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [Client.UploadProgress] = []
    func add(_ progress: Client.UploadProgress) {
        lock.lock()
        calls.append(progress)
        lock.unlock()
    }
    var all: [Client.UploadProgress] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }
}

final class ProgressTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("immich-progress-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func file(_ name: String, bytes: Int, fill: UInt8 = 7) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(repeating: fill, count: bytes).write(to: url)
        return url
    }

    private func client(_ transport: LibraryTransport) -> Client {
        Client(serverURL: URL(string: "https://photos.example.com")!, apiKey: "test-key", transport: transport)
    }

    /// Checks one file's progress calls: they only go up, are at least a step apart except the last, and the last one
    /// covers the whole file.
    private func check(
        _ calls: [Client.UploadProgress], total: Int64, file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let last = calls.last else { return XCTFail("no progress calls", file: file, line: line) }
        let step = Swift.max(total / 100, ProgressThrottle.minimumStep)
        var previous: Int64 = 0
        for (index, call) in calls.enumerated() {
            XCTAssertEqual(call.totalBytes, total, "call \(index)", file: file, line: line)
            if index > 0 {
                XCTAssertGreaterThan(call.bytesSent, previous, "call \(index) went down", file: file, line: line)
            }
            if index < calls.count - 1 {
                XCTAssertGreaterThanOrEqual(call.bytesSent - previous, step, "call \(index) too soon", file: file, line: line)
            }
            previous = call.bytesSent
        }
        XCTAssertEqual(last.bytesSent, total, file: file, line: line)
        XCTAssertLessThanOrEqual(Int64(calls.count), total / step + 1, file: file, line: line)
    }

    func testThrottle() {
        var throttle = ProgressThrottle(total: 1_000_000)
        XCTAssertEqual(throttle.step, ProgressThrottle.minimumStep)
        XCTAssertNil(throttle.add(100_000))
        XCTAssertEqual(throttle.add(200_000), 300_000)
        XCTAssertNil(throttle.add(262_143))
        XCTAssertEqual(throttle.add(1), 562_144)
        XCTAssertEqual(throttle.add(437_856), 1_000_000, "the end is always reported")
        XCTAssertNil(throttle.add(0), "and only once")

        XCTAssertEqual(ProgressThrottle(total: 100 << 20).step, 1 << 20, "1% for large files")
        var empty = ProgressThrottle(total: 0)
        XCTAssertEqual(empty.add(0), 0)
        XCTAssertNil(empty.add(0))
    }

    func testFileBodyReportsProgress() async throws {
        let url = try file("a.bin", bytes: 3 << 20 + 123)
        let calls = ProgressCalls()
        let body = ImmichAPI.fileBody(for: try UploadFile(url), chunkSize: 100_000, progress: { calls.add($0) })
        _ = try await Data(collecting: body, upTo: 1 << 24)
        check(calls.all, total: 3 << 20 + 123)

        // A second read of the body starts again from zero.
        _ = try await Data(collecting: body, upTo: 1 << 24)
        XCTAssertEqual(calls.all.filter { $0.bytesSent == 3 << 20 + 123 }.count, 2)
    }

    func testEmptyFileReportsOnce() async throws {
        let url = try file("empty.bin", bytes: 0)
        let calls = ProgressCalls()
        let body = ImmichAPI.fileBody(for: try UploadFile(url), progress: { calls.add($0) })
        _ = try await Data(collecting: body, upTo: 1 << 20)
        XCTAssertEqual(calls.all, [.init(bytesSent: 0, totalBytes: 0)])
        XCTAssertEqual(calls.all.first?.fractionCompleted, 1)
    }

    func testUploadAssetFromFileReportsProgress() async throws {
        let transport = LibraryTransport()
        let url = try file("a.jpg", bytes: 1_600_000)
        let calls = ProgressCalls()
        _ = try await client(transport).uploadAsset(fileURL: url, progress: { calls.add($0) })
        check(calls.all, total: 1_600_000)
        XCTAssertEqual(calls.all.last?.fractionCompleted, 1)
        let uploads = await transport.uploads
        XCTAssertEqual(uploads.count, 1)
    }

    func testUploadMissingReportsProgress() async throws {
        let transport = LibraryTransport()
        let known = ImmichAPI.sha1Checksum(of: Data("already there".utf8))
        await transport.set { $0.known = [known: "00000000-0000-4000-8000-0000000000aa"] }
        let knownURL = directory.appendingPathComponent("known.jpg")
        try Data("already there".utf8).write(to: knownURL)
        let big = try file("big.jpg", bytes: 700_000)
        let copy = try file("copy.jpg", bytes: 700_000)  // same contents: sent once, counted once
        let small = try file("small.jpg", bytes: 5, fill: 1)
        let next = try file("next.jpg", bytes: 300_000, fill: 2)  // second batch

        let log = ProgressLog()
        let results = await client(transport).uploadMissing(
            fileURLs: [knownURL, big, copy, small, next], batchSize: 4, maxConcurrentUploads: 3,
            onResult: { log.result($0) }, onProgress: { log.progress($0) })
        for result in results.dropFirst() {
            if case .failed(let error) = result.outcome { XCTFail("\(result.fileURL.lastPathComponent): \(error)") }
        }
        XCTAssertFalse(log.didOverlap, "callbacks overlapped")
        check(log.perFile(big), total: 700_000)
        check(log.perFile(small), total: 5)
        check(log.perFile(next), total: 300_000)
        XCTAssertEqual(log.perFile(knownURL).count + log.perFile(copy).count, 0, "files that weren't sent")
        let total: Int64 = 700_000 + 5 + 300_000
        XCTAssertEqual(log.last?.allBytesSent, total)
        XCTAssertEqual(log.last?.allBytesQueued, total)

        // The queued total only knows the first batch until the second is checked, and a file's progress comes
        // before its result.
        var finished: Set<URL> = []
        for event in log.events {
            switch event {
            case .progress(let p):
                XCTAssertFalse(finished.contains(p.fileURL), "progress after the result for \(p.fileURL)")
                if p.fileURL != next { XCTAssertEqual(p.allBytesQueued, 700_005) }
                XCTAssertLessThanOrEqual(p.allBytesSent, p.allBytesQueued)
            case .result(let r):
                finished.insert(r.fileURL)
            }
        }
    }

    func testRetriedCopyIsNotCountedTwice() async throws {
        let transport = LibraryTransport()
        let a = directory.appendingPathComponent("a.jpg")
        let b = directory.appendingPathComponent("b.jpg")
        try Data("short".utf8).write(to: a)
        try Data("short".utf8).write(to: b)
        // Grow a.jpg once its upload has started, so it fails and b.jpg goes up instead.
        let grown = Flags()
        await transport.set {
            $0.onUpload = {
                guard grown.all.isEmpty else { return }
                grown.add("a")
                if let handle = try? FileHandle(forWritingTo: a) {
                    handle.seekToEndOfFile()
                    handle.write(Data(" and longer".utf8))
                    try? handle.close()
                }
            }
        }
        let log = ProgressLog()
        let results = await client(transport).uploadMissing(
            fileURLs: [a, b], onResult: { log.result($0) }, onProgress: { log.progress($0) })
        guard case .failed = results[0].outcome else { return XCTFail("a: \(results[0].outcome)") }
        guard case .uploaded = results[1].outcome else { return XCTFail("b: \(results[1].outcome)") }
        XCTAssertEqual(log.last?.fileURL, b)
        XCTAssertEqual(log.last?.allBytesSent, 5, "a's bytes were counted again")
        XCTAssertEqual(log.last?.allBytesQueued, 5)
    }

    func testTrackerUndoAndQueue() {
        let log = ProgressLog()
        let tracker = UploadProgressTracker(onProgress: { log.progress($0) })
        let url = URL(fileURLWithPath: "/a.jpg")
        tracker.queue(100)
        let first = tracker.attempt(url)
        first.report(.init(bytesSent: 60, totalBytes: 100))
        first.undo()
        first.report(.init(bytesSent: 100, totalBytes: 100))  // a late read after the failure is dropped
        tracker.attempt(url).report(.init(bytesSent: 100, totalBytes: 100))
        let sent = log.events.compactMap { event -> Int64? in
            if case .progress(let p) = event { return p.allBytesSent }
            return nil
        }
        XCTAssertEqual(sent, [60, 100])
        tracker.queue(-100)
        tracker.attempt(url).report(.init(bytesSent: 0, totalBytes: 100))
        XCTAssertEqual(log.last?.allBytesQueued, 0)
    }

    func testNoProgressAfterUploadAssetThrows() async throws {
        let transport = LateReadTransport()
        let url = try file("a.jpg", bytes: 600_000)
        let client = Client(serverURL: URL(string: "https://photos.example.com")!, apiKey: "test-key", transport: transport)
        let calls = ProgressCalls()
        do {
            _ = try await client.uploadAsset(fileURL: url, progress: { calls.add($0) })
            XCTFail("expected an error")
        } catch {}
        // The body is read only now, after the call is over.
        let kept = await transport.body
        let body = try XCTUnwrap(kept)
        _ = try await Data(collecting: body, upTo: 1 << 24)
        XCTAssertEqual(calls.all, [])
    }

    func testTrailingClosureIsOnResult() async throws {
        let transport = LibraryTransport()
        let url = try file("a.jpg", bytes: 10)
        let log = ProgressLog()
        _ = await client(transport).uploadMissing(fileURLs: [url]) { log.result($0) }
        guard log.events.count == 1, case .result = log.events[0] else { return XCTFail("\(log.events)") }
    }
}

/// Keeps the request body and fails without reading it, so a test can read it after the call is over, like a
/// transport whose body writer outlives the request.
actor LateReadTransport: ClientTransport {
    private(set) var body: HTTPBody?

    func send(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        self.body = body
        throw URLError(.networkConnectionLost)
    }
}
