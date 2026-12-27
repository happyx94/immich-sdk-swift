import Foundation
import HTTPTypes
import OpenAPIRuntime
import XCTest

@testable import Immich

final class FileUploadTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("immich-upload-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeFile(_ name: String, bytes: Int) throws -> (URL, Data) {
        let data = Data((0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return (url, data)
    }

    private func chunks(_ body: HTTPBody) async throws -> [Int] {
        var sizes: [Int] = []
        for try await chunk in body { sizes.append(chunk.count) }
        return sizes
    }

    func testFileBodyReadsInChunks() async throws {
        let (url, data) = try makeFile("a.bin", bytes: 10_000)
        let body = try ImmichAPI.fileBody(at: url, chunkSize: 4096)
        XCTAssertEqual(body.length, .known(10_000))
        let sizes = try await chunks(body)
        XCTAssertEqual(sizes, [4096, 4096, 1808])
        let collected = try await Data(collecting: body, upTo: 1 << 20)
        XCTAssertEqual(collected, data)
    }

    func testFileBodyCanBeReadTwice() async throws {
        let (url, data) = try makeFile("twice.bin", bytes: 3000)
        let body = try ImmichAPI.fileBody(at: url, chunkSize: 1000)
        let first = try await Data(collecting: body, upTo: 1 << 20)
        let second = try await Data(collecting: body, upTo: 1 << 20)
        XCTAssertEqual(first, data)
        XCTAssertEqual(second, data)
    }

    func testEmptyFile() async throws {
        let (url, _) = try makeFile("empty.bin", bytes: 0)
        let body = try ImmichAPI.fileBody(at: url)
        let sizes = try await chunks(body)
        XCTAssertEqual(sizes, [])
    }

    func testFileThatShrinksThrows() async throws {
        let (url, _) = try makeFile("shrink.bin", bytes: 5000)
        let body = try ImmichAPI.fileBody(at: url, chunkSize: 1000)
        try Data(count: 2500).write(to: url)
        do {
            _ = try await Data(collecting: body, upTo: 1 << 20)
            XCTFail("expected FileChangedDuringUploadError")
        } catch let error as FileChangedDuringUploadError {
            XCTAssertEqual(error.expected, 5000)
            XCTAssertEqual(error.path, url.path)
        }
    }

    func testFileThatGrowsThrows() async throws {
        let (url, _) = try makeFile("grow.bin", bytes: 2000)
        let body = try ImmichAPI.fileBody(at: url, chunkSize: 1000)
        try Data(count: 2001).write(to: url)
        do {
            _ = try await Data(collecting: body, upTo: 1 << 20)
            XCTFail("expected FileChangedDuringUploadError")
        } catch is FileChangedDuringUploadError {}
    }

    func testDirectoryIsRejected() {
        XCTAssertThrowsError(try ImmichAPI.fileBody(at: directory)) { error in
            XCTAssertEqual(error as? NotARegularFileError, NotARegularFileError(path: self.directory.path))
        }
    }

    func testSymlinkIsAccepted() async throws {
        let (target, data) = try makeFile("target.bin", bytes: 5000)
        let link = directory.appendingPathComponent("link.jpg")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let body = try ImmichAPI.fileBody(at: link, chunkSize: 1024)
        XCTAssertEqual(body.length, .known(5000))
        let collected = try await Data(collecting: body, upTo: 1 << 20)
        XCTAssertEqual(collected, data)
    }

    func testExactMultipleOfChunkSize() async throws {
        let (url, _) = try makeFile("exact.bin", bytes: 3072)
        let sizes = try await chunks(try ImmichAPI.fileBody(at: url, chunkSize: 1024))
        XCTAssertEqual(sizes, [1024, 1024, 1024])
    }

    func testChunkLargerThanFile() async throws {
        let (url, _) = try makeFile("small.bin", bytes: 10)
        let sizes = try await chunks(try ImmichAPI.fileBody(at: url, chunkSize: 1024))
        XCTAssertEqual(sizes, [10])
    }

    func testTruncatedMidReadThrows() async throws {
        let (url, _) = try makeFile("mid-shrink.bin", bytes: 4096)
        let chunks = FileChunks(url: url, size: 4096, chunkSize: 1024)
        let iterator = chunks.makeAsyncIterator()
        let first = try await iterator.next()
        XCTAssertEqual(first?.count, 1024)
        let writer = try FileHandle(forWritingTo: url)
        try writer.truncate(atOffset: 1500)
        try writer.close()
        do {
            while try await iterator.next() != nil {}
            XCTFail("expected FileChangedDuringUploadError")
        } catch is FileChangedDuringUploadError {}
    }

    func testAppendedMidReadThrows() async throws {
        let (url, _) = try makeFile("mid-grow.bin", bytes: 2048)
        let iterator = FileChunks(url: url, size: 2048, chunkSize: 1024).makeAsyncIterator()
        _ = try await iterator.next()
        let writer = try FileHandle(forWritingTo: url)
        try writer.seekToEnd()
        try writer.write(contentsOf: Data([1, 2, 3]))
        try writer.close()
        do {
            while try await iterator.next() != nil {}
            XCTFail("expected FileChangedDuringUploadError")
        } catch is FileChangedDuringUploadError {}
    }

    func testCancelledTaskStopsReading() async throws {
        let (url, _) = try makeFile("cancel.bin", bytes: 4096)
        let body = try ImmichAPI.fileBody(at: url, chunkSize: 1024)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Data(collecting: body, upTo: 1 << 20)
        }
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {}
    }

    func testUploadSurfacesSizeChange() async throws {
        let (url, _) = try makeFile("IMG_0003.jpg", bytes: 4096)
        let transport = ShrinkingTransport(file: url)
        let client = Client(
            serverURL: URL(string: "https://photos.example.com")!,
            apiKey: "test-key",
            transport: transport)
        do {
            _ = try await client.uploadAsset(fileURL: url)
            XCTFail("expected FileChangedDuringUploadError")
        } catch {
            XCTAssertTrue(Self.contains(error, FileChangedDuringUploadError.self), "\(error)")
        }
    }

    /// The generated client wraps transport errors in ClientError; look through underlyingError.
    static func contains<E: Error>(_ error: any Error, _ type: E.Type) -> Bool {
        if error is E { return true }
        if let wrapped = error as? ClientError { return contains(wrapped.underlyingError, type) }
        return false
    }

    func testMissingFileIsRejected() {
        XCTAssertThrowsError(try ImmichAPI.fileBody(at: directory.appendingPathComponent("nope.jpg")))
    }

    func testUploadFromFileSendsFileContents() async throws {
        let (url, data) = try makeFile("IMG_0002.jpg", bytes: 700_000)
        let transport = StubTransport(
            status: .created, json: #"{"id":"0b0c7d3e-6d0e-4b8f-9c55-2f1a2b3c4d5e","status":"created"}"#)
        let client = Client(
            serverURL: URL(string: "https://photos.example.com")!,
            apiKey: "test-key",
            transport: transport)

        let result = try await client.uploadAsset(fileURL: url)
        XCTAssertEqual(result.id, "0b0c7d3e-6d0e-4b8f-9c55-2f1a2b3c4d5e")

        let sentRequests = await transport.requests
        let body = try XCTUnwrap(sentRequests.first?.body)
        XCTAssertNotNil(body.range(of: Data(#"filename="IMG_0002.jpg"; name="assetData""#.utf8)))
        XCTAssertNotNil(body.range(of: data), "file bytes missing from the multipart body")
        XCTAssertNotNil(body.range(of: Data(#"name="fileModifiedAt""#.utf8)))
    }
}

/// Shrinks the file just before reading the request body, like another process truncating it mid-upload.
struct ShrinkingTransport: ClientTransport {
    let file: URL

    func send(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        try Data(count: 10).write(to: file)
        if let body { _ = try await Data(collecting: body, upTo: 1 << 24) }
        return (HTTPResponse(status: .created), nil)
    }
}
