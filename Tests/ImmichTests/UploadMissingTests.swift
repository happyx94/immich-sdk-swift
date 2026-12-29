import Foundation
import HTTPTypes
import OpenAPIRuntime
import XCTest

@testable import Immich

/// A fake library: answers `checkBulkUpload` from the checksums it knows and stores uploads.
actor LibraryTransport: ClientTransport {
    struct Upload: Sendable {
        var checksum: String?
        var body: Data
    }

    var known: [String: String] = [:]
    var trashed: Set<String> = []
    /// Answers for specific checksums. `nil` leaves the item out of the response.
    var overrides: [String: String?] = [:]
    var checkStatus = 200
    var duplicateOnUpload = false
    /// If set, uploads are answered with this status after the body is read.
    var uploadStatus: Int?
    var uploadDelay: UInt64 = 0
    /// While true, uploads wait (for at most 10 s) before reading the body.
    var holdUploads = false
    var onCheck: (@Sendable () -> Void)?
    var onUpload: (@Sendable () -> Void)?

    private(set) var checks: [[[String: String]]] = []
    private(set) var uploads: [Upload] = []
    private(set) var inFlight = 0
    private(set) var maxInFlight = 0
    private var nextID = 0

    func set(_ change: @Sendable (isolated LibraryTransport) -> Void) {
        change(self)
    }

    func send(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        switch operationID {
        case "checkBulkUpload":
            onCheck?()
            let data = try await Data(collecting: body!, upTo: 1 << 20)
            let dto = try JSONSerialization.jsonObject(with: data) as! [String: [[String: String]]]
            let items = dto["assets"]!
            checks.append(items)
            if checkStatus != 200 { return (HTTPResponse(status: .init(code: checkStatus)), nil) }
            var results: [String] = []
            for item in items {
                let id = item["id"]!, checksum = item["checksum"]!
                if let override = overrides[checksum] {
                    if let override { results.append(override.replacingOccurrences(of: "$ID", with: id)) }
                } else if let asset = known[checksum] {
                    results.append(
                        #"{"id":"\#(id)","action":"reject","reason":"duplicate","assetId":"\#(asset)","isTrashed":\#(trashed.contains(checksum))}"#)
                } else {
                    results.append(#"{"id":"\#(id)","action":"accept"}"#)
                }
            }
            return json(.ok, #"{"results":[\#(results.joined(separator: ","))]}"#)
        case "uploadAsset":
            inFlight += 1
            maxInFlight = max(maxInFlight, inFlight)
            defer { inFlight -= 1 }
            onUpload?()
            var held = 0
            while holdUploads, held < 1000 {
                held += 1
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            if uploadDelay > 0 { try await Task.sleep(nanoseconds: uploadDelay) }
            let data = try await Data(collecting: body!, upTo: 1 << 24)
            let checksum = request.headerFields[HTTPField.Name("x-immich-checksum")!]
            uploads.append(Upload(checksum: checksum, body: data))
            if let uploadStatus { return json(.init(code: uploadStatus), #"{"message":"nope"}"#) }
            if duplicateOnUpload, let checksum, let id = known[checksum] {
                return json(.ok, #"{"id":"\#(id)","status":"duplicate"}"#)
            }
            nextID += 1
            let id = String(format: "00000000-0000-4000-8000-%012d", nextID)
            if let checksum { known[checksum] = id }
            return json(.created, #"{"id":"\#(id)","status":"created"}"#)
        default:
            XCTFail("unexpected \(operationID)")
            return (HTTPResponse(status: .notFound), nil)
        }
    }

    private func json(_ status: HTTPResponse.Status, _ body: String) -> (HTTPResponse, HTTPBody?) {
        var response = HTTPResponse(status: status)
        response.headerFields[.contentType] = "application/json"
        return (response, HTTPBody(body))
    }
}

/// Collects onResult calls.
final class ResultLog: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    func add(_ url: URL) {
        lock.lock()
        urls.append(url)
        lock.unlock()
    }
    var all: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return urls
    }
}

/// Collects names from concurrent code.
final class Flags: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String] = []
    func add(_ name: String) {
        lock.lock()
        names.append(name)
        lock.unlock()
    }
    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return names
    }
}

final class UploadMissingTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("immich-missing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func file(_ name: String, _ content: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(content.utf8).write(to: url)
        return url
    }

    private func sha1(_ content: String) -> String {
        ImmichAPI.sha1Checksum(of: Data(content.utf8))
    }

    private func client(_ transport: LibraryTransport) -> Client {
        Client(serverURL: URL(string: "https://photos.example.com")!, apiKey: "test-key", transport: transport)
    }

    private static let existing = "00000000-0000-4000-8000-0000000000aa"
    private static let inTrash = "00000000-0000-4000-8000-0000000000bb"

    func testSkipsKnownFilesAndUploadsTheRest() async throws {
        let transport = LibraryTransport()
        let known = sha1("already there"), trash = sha1("in the trash")
        await transport.set {
            $0.known = [known: Self.existing, trash: Self.inTrash]
            $0.trashed = [trash]
        }
        let urls = [
            try file("a.jpg", "already there"),
            try file("b.jpg", "new file b"),
            directory.appendingPathComponent("missing.jpg"),
            try file("c.jpg", "new file c"),
            try file("d.jpg", "new file b"),
            directory!,
            try file("e.jpg", "in the trash"),
        ]
        let log = ResultLog()
        let results = await client(transport).uploadMissing(fileURLs: urls, onResult: { log.add($0.fileURL) })

        XCTAssertEqual(results.map(\.fileURL), urls)
        XCTAssertEqual(log.all.count, urls.count)
        guard case .alreadyOnServer(Self.existing, false) = results[0].outcome else {
            return XCTFail("a: \(results[0].outcome)")
        }
        guard case .uploaded(let bID) = results[1].outcome else { return XCTFail("b: \(results[1].outcome)") }
        guard case .failed = results[2].outcome else { return XCTFail("missing: \(results[2].outcome)") }
        XCTAssertNil(results[2].checksum)
        guard case .uploaded(let cID) = results[3].outcome else { return XCTFail("c: \(results[3].outcome)") }
        XCTAssertNotEqual(bID, cID)
        guard case .alreadyOnServer(bID, false) = results[4].outcome else {
            return XCTFail("d should point at b's asset: \(results[4].outcome)")
        }
        guard case .failed(let dirError) = results[5].outcome, dirError is NotARegularFileError else {
            return XCTFail("directory: \(results[5].outcome)")
        }
        guard case .alreadyOnServer(Self.inTrash, true) = results[6].outcome else {
            return XCTFail("e: \(results[6].outcome)")
        }
        XCTAssertEqual(results[1].checksum, sha1("new file b"))

        let uploads = await transport.uploads
        XCTAssertEqual(uploads.count, 2, "only b and c should be sent")
        for upload in uploads {
            XCTAssertNotNil(upload.checksum)
        }
        let checks = await transport.checks
        XCTAssertEqual(checks.count, 1)
        XCTAssertEqual(checks.first?.count, 4, "one item per unique checksum")
        for item in checks.first ?? [] {
            XCTAssertEqual(item["id"], item["checksum"])
        }
    }

    func testBatchesAndRerunSendsNothing() async throws {
        let transport = LibraryTransport()
        let urls = try (0..<5).map { try file("\($0).jpg", "content \($0)") }
        let results = await client(transport).uploadMissing(fileURLs: urls, batchSize: 2)
        let checks = await transport.checks
        XCTAssertEqual(checks.map(\.count), [2, 2, 1])
        for result in results {
            guard case .uploaded = result.outcome else { return XCTFail("\(result.fileURL): \(result.outcome)") }
        }

        let again = await client(transport).uploadMissing(fileURLs: urls)
        for result in again {
            guard case .alreadyOnServer = result.outcome else { return XCTFail("rerun: \(result.outcome)") }
        }
        let uploads = await transport.uploads
        XCTAssertEqual(uploads.count, 5)
    }

    func testLimitsConcurrentUploads() async throws {
        let transport = LibraryTransport()
        await transport.set { $0.uploadDelay = 30_000_000 }
        let urls = try (0..<8).map { try file("\($0).jpg", "file \($0)") }
        _ = await client(transport).uploadMissing(fileURLs: urls, maxConcurrentUploads: 3)
        let maxInFlight = await transport.maxInFlight
        let uploads = await transport.uploads
        XCTAssertLessThanOrEqual(maxInFlight, 3)
        XCTAssertGreaterThanOrEqual(maxInFlight, 2, "uploads never overlapped")
        XCTAssertEqual(uploads.count, 8)
    }

    func testCheckFailureFailsTheBatch() async throws {
        let transport = LibraryTransport()
        await transport.set { $0.checkStatus = 500 }
        let urls = [try file("a.jpg", "a"), try file("b.jpg", "b")]
        let results = await client(transport).uploadMissing(fileURLs: urls)
        for result in results {
            guard case .failed(ImmichError.unexpectedStatus(500, operation: "checkBulkUpload")) = result.outcome else {
                return XCTFail("\(result.outcome)")
            }
            XCTAssertNotNil(result.checksum)
        }
        let uploads = await transport.uploads
        XCTAssertTrue(uploads.isEmpty)
    }

    func testRejectedAndMissingAnswers() async throws {
        let transport = LibraryTransport()
        let notPhoto = sha1("not a photo"), leftOut = sha1("left out")
        await transport.set {
            let answers: [String: String?] = [
                notPhoto: #"{"id":"$ID","action":"reject","reason":"unsupported-format"}"#,
                leftOut: String?.none,
            ]
            $0.overrides = answers
        }
        let urls = [try file("a.txt", "not a photo"), try file("b.jpg", "left out"), try file("c.jpg", "fine")]
        let results = await client(transport).uploadMissing(fileURLs: urls)
        guard case .failed(let a as UploadRejectedError) = results[0].outcome, a.reason == "unsupported-format" else {
            return XCTFail("a: \(results[0].outcome)")
        }
        guard case .failed(let b as UploadRejectedError) = results[1].outcome, b.reason == "no result" else {
            return XCTFail("b: \(results[1].outcome)")
        }
        guard case .uploaded = results[2].outcome else { return XCTFail("c: \(results[2].outcome)") }
    }

    func testFileRewrittenAfterHashIsNotSent() async throws {
        let transport = LibraryTransport()
        let a = try file("a.jpg", "original!")
        let b = try file("b.jpg", "untouched")
        await transport.set {
            $0.onCheck = {
                try? Data("rewritten".utf8).write(to: a)
                try? FileManager.default.setAttributes(
                    [.modificationDate: Date().addingTimeInterval(3600)], ofItemAtPath: a.path)
            }
        }
        let results = await client(transport).uploadMissing(fileURLs: [a, b])
        guard case .failed(let error as FileChangedDuringUploadError) = results[0].outcome else {
            return XCTFail("a: \(results[0].outcome)")
        }
        XCTAssertEqual(error.path, a.path)
        guard case .uploaded = results[1].outcome else { return XCTFail("b: \(results[1].outcome)") }
        let uploads = await transport.uploads
        XCTAssertEqual(uploads.map(\.checksum), [sha1("untouched")])
    }

    func testDuplicateAnswerOnUploadIsReportedAsAlreadyOnServer() async throws {
        let transport = LibraryTransport()
        let raced = sha1("raced")
        await transport.set {
            $0.overrides = [raced: #"{"id":"$ID","action":"accept"}"#]
            $0.known = [raced: Self.existing]
            $0.duplicateOnUpload = true
        }
        let results = await client(transport).uploadMissing(fileURLs: [try file("a.jpg", "raced")])
        guard case .alreadyOnServer(Self.existing, false) = results[0].outcome else {
            return XCTFail("\(results[0].outcome)")
        }
    }

    func testFailedCopyFallsBackToTheNextIdenticalFile() async throws {
        let transport = LibraryTransport()
        let a = try file("a.jpg", "same")
        let b = try file("b.jpg", "same")
        await transport.set { $0.onCheck = { try? FileManager.default.removeItem(at: a) } }
        let results = await client(transport).uploadMissing(fileURLs: [a, b])
        guard case .failed = results[0].outcome else { return XCTFail("a: \(results[0].outcome)") }
        guard case .uploaded = results[1].outcome else { return XCTFail("b: \(results[1].outcome)") }
        let uploads = await transport.uploads
        XCTAssertEqual(uploads.count, 1)
    }

    func testServerErrorFailsTheWholeGroup() async throws {
        let transport = LibraryTransport()
        await transport.set { $0.uploadStatus = 500 }
        let a = try file("a.jpg", "same")
        let b = try file("b.jpg", "same")
        let results = await client(transport).uploadMissing(fileURLs: [a, b])
        for result in results {
            guard case .failed = result.outcome else { return XCTFail("\(result.fileURL.lastPathComponent): \(result.outcome)") }
        }
        let uploads = await transport.uploads
        XCTAssertEqual(uploads.count, 1, "the same bytes were sent again after a server error")
    }

    func testFileGrowingDuringUploadFails() async throws {
        let transport = LibraryTransport()
        let a = try file("a.jpg", "short")
        await transport.set {
            $0.onUpload = {
                // After the pre-upload check, before the body is read.
                let handle = try? FileHandle(forWritingTo: a)
                _ = try? handle?.seekToEnd()
                try? handle?.write(contentsOf: Data(" and longer".utf8))
                try? handle?.close()
            }
        }
        let results = await client(transport).uploadMissing(fileURLs: [a])
        guard case .failed(let error) = results[0].outcome else { return XCTFail("\(results[0].outcome)") }
        let underlying = (error as? ClientError)?.underlyingError ?? error
        XCTAssertTrue(underlying is FileChangedDuringUploadError, "\(error)")
    }

    func testFileReplacedDuringUploadFails() async throws {
        let transport = LibraryTransport()
        let a = try file("a.jpg", "first")
        let replacement = try file("tmp", "other")
        let modified = try FileManager.default.attributesOfItem(atPath: a.path)[.modificationDate] as! Date
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: replacement.path)
        await transport.set {
            $0.onUpload = {
                try? FileManager.default.removeItem(at: a)
                try? FileManager.default.moveItem(at: replacement, to: a)
            }
        }
        let results = await client(transport).uploadMissing(fileURLs: [a])
        guard case .failed(let error) = results[0].outcome else { return XCTFail("\(results[0].outcome)") }
        let underlying = (error as? ClientError)?.underlyingError ?? error
        XCTAssertTrue(underlying is FileChangedDuringUploadError, "\(error)")
    }

    func testCancellationStopsAndFillsTheRest() async throws {
        let transport = LibraryTransport()
        await transport.set { $0.uploadDelay = 200_000_000 }
        let urls = try (0..<6).map { try file("\($0).jpg", "cancel \($0)") }
        let client = client(transport)
        let task = Task { await client.uploadMissing(fileURLs: urls, batchSize: 3, maxConcurrentUploads: 1) }
        // Wait for the first upload to start, then cancel.
        for _ in 0..<200 {
            if await transport.inFlight > 0 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        task.cancel()
        let results = await task.value
        XCTAssertEqual(results.map(\.fileURL), urls)
        let checks = await transport.checks
        XCTAssertEqual(checks.count, 1, "no second batch after cancelling")
        var cancelled = 0
        for result in results {
            if case .failed(let error) = result.outcome {
                XCTAssertTrue(error is CancellationError, "\(error)")
                cancelled += 1
            }
        }
        XCTAssertGreaterThanOrEqual(cancelled, 5)
    }

    func testHashesTheNextBatchWhileUploading() async throws {
        let transport = LibraryTransport()
        await transport.set { $0.holdUploads = true }
        let urls = try (0..<4).map { try file("\($0).jpg", "pipelined \($0)") }
        let duringUpload = Flags()
        let results = await client(transport).uploadMissing(
            fileURLs: urls, isFavorite: false, batchSize: 2, maxConcurrentUploads: 2, onResult: nil,
            hash: { file in
                let name = file.url.lastPathComponent
                if name == "2.jpg" || name == "3.jpg" {
                    // Batch 1's uploads are held, so they are still in flight unless hashing waited for them.
                    var waited = 0
                    while await transport.inFlight == 0, waited < 500 {
                        waited += 1
                        try await Task.sleep(nanoseconds: 10_000_000)
                    }
                    if await transport.inFlight > 0 { duringUpload.add(name) }
                }
                if name == "3.jpg" { await transport.set { $0.holdUploads = false } }
                return try await ImmichAPI.sha1Checksum(for: file)
            })
        for result in results {
            guard case .uploaded = result.outcome else { return XCTFail("\(result.fileURL): \(result.outcome)") }
        }
        // Batch 2 is hashed while batch 1 uploads; batch 1 is hashed before anything is in flight.
        XCTAssertEqual(Set(duringUpload.all), ["2.jpg", "3.jpg"])
        let checks = await transport.checks
        XCTAssertEqual(checks.map(\.count), [2, 2])
    }

    func testResultsComeBatchByBatch() async throws {
        let transport = LibraryTransport()
        await transport.set { $0.uploadDelay = 50_000_000 }
        let urls = [
            try file("a.jpg", "batch one a"),
            try file("b.jpg", "batch one b"),
            directory.appendingPathComponent("gone.jpg"),
            try file("c.jpg", "batch two c"),
            try file("d.jpg", "batch three d"),
        ]
        let log = ResultLog()
        let results = await client(transport).uploadMissing(
            fileURLs: urls, batchSize: 2, maxConcurrentUploads: 2, onResult: { log.add($0.fileURL) })
        XCTAssertEqual(results.map(\.fileURL), urls)
        let seen = log.all
        XCTAssertEqual(seen.count, urls.count)
        // Each batch's results come before the next batch's, and a read error comes before its batch's uploads.
        XCTAssertEqual(Set(seen[0..<2]), Set(urls[0..<2]))
        XCTAssertEqual(Array(seen[2..<5]), Array(urls[2..<5]))
        guard case .failed = results[2].outcome else { return XCTFail("gone: \(results[2].outcome)") }
    }

    func testCancellationStopsHashingAhead() async throws {
        let transport = LibraryTransport()
        await transport.set { $0.uploadDelay = 200_000_000 }
        let urls = try (0..<9).map { try file("\($0).jpg", "ahead \($0)") }
        let hashed = Flags()
        let client = client(transport)
        let task = Task {
            await client.uploadMissing(
                fileURLs: urls, isFavorite: false, batchSize: 3, maxConcurrentUploads: 1, onResult: nil,
                hash: { file in
                    try await Task.sleep(nanoseconds: 20_000_000)
                    hashed.add(file.url.lastPathComponent)
                    return try await ImmichAPI.sha1Checksum(for: file)
                })
        }
        for _ in 0..<200 {
            if await transport.inFlight > 0 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let before = hashed.all.count
        task.cancel()
        let results = await task.value
        XCTAssertEqual(results.map(\.fileURL), urls)
        let checks = await transport.checks
        XCTAssertEqual(checks.count, 1)
        // At most the file being hashed right at the cancel is counted after it.
        XCTAssertLessThanOrEqual(hashed.all.count, before + 1, "kept hashing after the cancel")
        XCTAssertLessThan(hashed.all.count, 9)
        for result in results.dropFirst(3) {
            guard case .failed(let error) = result.outcome, error is CancellationError else {
                return XCTFail("\(result.fileURL.lastPathComponent): \(result.outcome)")
            }
        }
    }

    func testEmptyInput() async {
        let results = await client(LibraryTransport()).uploadMissing(fileURLs: [])
        XCTAssertTrue(results.isEmpty)
    }

    func testDryRunChecksButSendsNothing() async throws {
        let transport = LibraryTransport()
        let known = sha1("already there"), trash = sha1("in the trash"), bad = sha1("bad format")
        await transport.set {
            $0.known = [known: Self.existing, trash: Self.inTrash]
            $0.trashed = [trash]
            $0.overrides[bad] = #"{"id":"$ID","action":"reject","reason":"unsupported-format"}"#
        }
        let urls = [
            try file("a.jpg", "already there"),
            try file("b.jpg", "new file b"),
            directory.appendingPathComponent("missing.jpg"),
            try file("c.jpg", "new file b"),
            try file("d.jpg", "in the trash"),
            try file("e.jpg", "bad format"),
        ]
        let log = ResultLog()
        let results = await client(transport).dryRunUploadMissing(fileURLs: urls, onResult: { log.add($0.fileURL) })

        XCTAssertEqual(results.map(\.fileURL), urls)
        XCTAssertEqual(Set(log.all), Set(urls))
        XCTAssertEqual(log.all.count, urls.count)
        guard case .alreadyOnServer(Self.existing, false) = results[0].outcome else {
            return XCTFail("a: \(results[0].outcome)")
        }
        guard case .wouldUpload = results[1].outcome else { return XCTFail("b: \(results[1].outcome)") }
        XCTAssertEqual(results[1].checksum, sha1("new file b"))
        guard case .failed = results[2].outcome else { return XCTFail("missing: \(results[2].outcome)") }
        XCTAssertNil(results[2].checksum)
        // Identical files in one batch both read wouldUpload, although a real run sends one.
        guard case .wouldUpload = results[3].outcome else { return XCTFail("c: \(results[3].outcome)") }
        guard case .alreadyOnServer(Self.inTrash, true) = results[4].outcome else {
            return XCTFail("d: \(results[4].outcome)")
        }
        guard case .failed(let rejected) = results[5].outcome, let rejection = rejected as? UploadRejectedError,
            rejection.reason == "unsupported-format"
        else {
            return XCTFail("e: \(results[5].outcome)")
        }

        let uploads = await transport.uploads
        XCTAssertTrue(uploads.isEmpty, "a dry run must not upload")
        let checks = await transport.checks
        XCTAssertEqual(checks.count, 1)

        // A real run afterwards still sends the new file once.
        let real = await client(transport).uploadMissing(fileURLs: urls)
        guard case .uploaded = real[1].outcome else { return XCTFail("real b: \(real[1].outcome)") }
        let sent = await transport.uploads.count
        XCTAssertEqual(sent, 1)
    }

    func testDryRunAcrossBatchesAndCheckFailure() async throws {
        let transport = LibraryTransport()
        let urls = try (0..<5).map { try file("\($0).jpg", "content \($0)") }
        let results = await client(transport).dryRunUploadMissing(fileURLs: urls, batchSize: 2)
        let checks = await transport.checks
        XCTAssertEqual(checks.map(\.count), [2, 2, 1])
        for result in results {
            guard case .wouldUpload = result.outcome else { return XCTFail("\(result.fileURL): \(result.outcome)") }
        }
        let uploads = await transport.uploads
        XCTAssertTrue(uploads.isEmpty)

        await transport.set { $0.checkStatus = 500 }
        let failed = await client(transport).dryRunUploadMissing(fileURLs: urls)
        for result in failed {
            guard case .failed = result.outcome else { return XCTFail("\(result.fileURL): \(result.outcome)") }
        }
    }

    func testDryRunEmptyInput() async {
        let results = await client(LibraryTransport()).dryRunUploadMissing(fileURLs: [])
        XCTAssertTrue(results.isEmpty)
    }
}
