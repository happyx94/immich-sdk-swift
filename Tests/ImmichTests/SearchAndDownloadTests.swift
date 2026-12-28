import Foundation
import HTTPTypes
import OpenAPIRuntime
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

#if canImport(Darwin)
    import Darwin
#elseif canImport(Android)
    import Android
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

@testable import Immich

/// Answers requests in order from a list of canned responses and records what was sent.
actor ScriptedTransport: ClientTransport {
    struct Reply: Sendable {
        var status: HTTPResponse.Status = .ok
        var contentType = "application/json"
        var body: HTTPBody
        var headers: HTTPFields
        init(
            status: HTTPResponse.Status = .ok, contentType: String = "application/json", body: HTTPBody,
            headers: HTTPFields = [:]
        ) {
            self.status = status
            self.contentType = contentType
            self.body = body
            self.headers = headers
        }
        init(json: String) { self.init(body: HTTPBody(json)) }
    }

    private(set) var requests: [(request: HTTPRequest, body: Data?)] = []
    private var replies: [Reply]

    init(_ replies: [Reply]) {
        self.replies = replies
    }

    func send(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var data: Data?
        if let body { data = try await Data(collecting: body, upTo: 1 << 20) }
        requests.append((request, data))
        guard !replies.isEmpty else { throw URLError(.badServerResponse) }
        let reply = replies.removeFirst()
        var response = HTTPResponse(status: reply.status, headerFields: reply.headers)
        response.headerFields[.contentType] = reply.contentType
        return (response, reply.body)
    }

    var bodies: [Data] { requests.map { $0.body ?? Data() } }

    nonisolated func sentJSON() async throws -> [[String: Any]] {
        try await bodies.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
    }
}

/// A body that arrives in the given chunks.
func chunkedBody(_ chunks: [ArraySlice<UInt8>], length: HTTPBody.Length) -> HTTPBody {
    let stream = AsyncThrowingStream<ArraySlice<UInt8>, any Error> { continuation in
        for chunk in chunks { continuation.yield(chunk) }
        continuation.finish()
    }
    return HTTPBody(stream, length: length, iterationBehavior: .single)
}

func assetJSON(_ id: String) -> String {
    """
    {"id": "\(id)", "checksum": "c", "createdAt": "2026-01-02T03:04:05.000Z", "duration": null,
     "fileCreatedAt": "2026-01-02T03:04:05.000Z", "fileModifiedAt": "2026-01-02T03:04:05.000Z",
     "hasMetadata": true, "height": 12, "width": 16, "isArchived": false, "isEdited": false, "isFavorite": false,
     "isOffline": false, "isTrashed": false, "localDateTime": "2026-01-02T03:04:05.000Z",
     "originalFileName": "\(id).jpg", "originalPath": "/data/\(id).jpg", "ownerId": "u1", "thumbhash": null,
     "type": "IMAGE", "updatedAt": "2026-01-02T03:04:05.000Z", "visibility": "timeline"}
    """
}

func pageJSON(_ ids: [String], nextCursor: String? = nil, nextPage: String? = nil) -> String {
    func quoted(_ s: String?) -> String { s.map { "\"\($0)\"" } ?? "null" }
    return """
        {"assets": {"count": \(ids.count), "items": [\(ids.map(assetJSON).joined(separator: ","))],
         "nextCursor": \(quoted(nextCursor)), "nextPage": \(quoted(nextPage))}}
        """
}

final class SearchPagingTests: XCTestCase {
    func client(_ transport: ScriptedTransport) -> Client {
        Client(serverURL: URL(string: "https://photos.example.com")!, apiKey: "k", transport: transport)
    }

    func testCursorPaging() async throws {
        let transport = ScriptedTransport([
            .init(json: pageJSON(["a1", "a2"], nextCursor: "c1")),
            .init(json: pageJSON(["a3"], nextCursor: "c2")),
            .init(json: pageJSON([])),
        ])
        var query = Components.Schemas.MetadataSearchDto(size: 2)
        query.orderBy = .init(direction: .asc, field: .fileCreatedAt)

        var pages: [[String]] = []
        for try await page in client(transport).searchAssetPages(query) {
            pages.append(page.map(\.id))
        }
        XCTAssertEqual(pages, [["a1", "a2"], ["a3"], []])

        let sent = try await transport.sentJSON()
        XCTAssertEqual(sent.count, 3)
        XCTAssertNil(sent[0]["cursor"])
        XCTAssertEqual(sent[1]["cursor"] as? String, "c1")
        XCTAssertEqual(sent[2]["cursor"] as? String, "c2")
        for body in sent {
            XCTAssertNil(body["page"], "page must not be mixed with cursor")
            XCTAssertEqual(body["size"] as? Int, 2)
            XCTAssertNotNil(body["orderBy"])
        }
        let paths = await transport.requests.map(\.request.path)
        XCTAssertEqual(paths, ["/search/metadata", "/search/metadata", "/search/metadata"])
    }

    func testLegacyPagePaging() async throws {
        let transport = ScriptedTransport([
            .init(json: pageJSON(["a1"], nextPage: "2")),
            .init(json: pageJSON(["a2"], nextPage: "3")),
            .init(json: pageJSON(["a3"])),
        ])
        let assets = try await client(transport).searchAssetPages(.init(size: 1)).all()
        XCTAssertEqual(assets.map(\.id), ["a1", "a2", "a3"])

        let sent = try await transport.sentJSON()
        XCTAssertNil(sent[0]["page"])
        XCTAssertEqual(sent[1]["page"] as? Int, 2)
        XCTAssertEqual(sent[2]["page"] as? Int, 3)
        for body in sent { XCTAssertNil(body["cursor"]) }
    }

    func testSinglePage() async throws {
        let transport = ScriptedTransport([.init(json: pageJSON(["a1"]))])
        let assets = try await client(transport).searchAssetPages().all()
        XCTAssertEqual(assets.map(\.id), ["a1"])
        let count = await transport.requests.count
        XCTAssertEqual(count, 1)
    }

    func testStopsWhenLoopBreaks() async throws {
        let transport = ScriptedTransport([
            .init(json: pageJSON(["a1"], nextCursor: "c1")),
            .init(json: pageJSON(["a2"], nextCursor: "c2")),
        ])
        for try await _ in client(transport).searchAssetPages() { break }
        let count = await transport.requests.count
        XCTAssertEqual(count, 1, "no request past the page the caller stopped at")
    }

    func testRepeatedCursorThrows() async throws {
        let transport = ScriptedTransport([
            .init(json: pageJSON(["a1"], nextCursor: "c1")),
            .init(json: pageJSON(["a2"], nextCursor: "c1")),
            .init(json: pageJSON(["a3"])),
        ])
        var iterator = client(transport).searchAssetPages().makeAsyncIterator()
        _ = try await iterator.next()
        do {
            _ = try await iterator.next()
            XCTFail("expected repeatedPage")
        } catch let error as ImmichPagingError {
            XCTAssertEqual(error.code, .repeatedPage)
            XCTAssertEqual(error.operation, "searchAssets")
        }
        let after = try await iterator.next()
        XCTAssertNil(after, "iteration ends after an error")
        let count = await transport.requests.count
        XCTAssertEqual(count, 2)
    }

    func testInvalidNextPageThrows() async throws {
        let transport = ScriptedTransport([.init(json: pageJSON(["a1"], nextPage: "two"))])
        do {
            _ = try await client(transport).searchAssetPages().all()
            XCTFail("expected invalidNextPage")
        } catch let error as ImmichPagingError {
            XCTAssertEqual(error, ImmichPagingError(.invalidNextPage, operation: "searchAssets", value: "two"))
        }
    }

    func testPageNumbersForCursorRequestThrow() async throws {
        // An older server ignores orderBy's shape and answers with a page number; sending it back with orderBy is a
        // 400, so the sequence stops instead.
        let transport = ScriptedTransport([
            .init(json: pageJSON(["a1"], nextPage: "2")),
            .init(json: pageJSON(["a2"])),
        ])
        var query = Components.Schemas.MetadataSearchDto()
        query.orderBy = .init(direction: .desc, field: .fileCreatedAt)
        var iterator = client(transport).searchAssetPages(query).makeAsyncIterator()
        do {
            _ = try await iterator.next()
            XCTFail("expected unsupportedPaging")
        } catch let error as ImmichPagingError {
            XCTAssertEqual(error.code, .unsupportedPaging)
        }
        let count = await transport.requests.count
        XCTAssertEqual(count, 1)
    }

    func testCancelledTaskStopsPaging() async throws {
        let transport = ScriptedTransport([
            .init(json: pageJSON(["a1"], nextCursor: "c1")),
            .init(json: pageJSON(["a2"])),
        ])
        let pages = client(transport).searchAssetPages()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await pages.all()
        }
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {}
        let count = await transport.requests.count
        XCTAssertEqual(count, 0)
    }

    func testUndocumentedStatusThrows() async throws {
        let transport = ScriptedTransport([
            .init(status: .badRequest, body: HTTPBody(#"{"message":"Invalid cursor"}"#))
        ])
        do {
            _ = try await client(transport).searchAssetPages().all()
            XCTFail("expected unexpectedStatus")
        } catch let error as ImmichError {
            XCTAssertEqual(error, .unexpectedStatus(400, operation: "searchAssets"))
        }
    }

    func testSmartSearchPaging() async throws {
        let transport = ScriptedTransport([
            .init(json: pageJSON(["a1"], nextCursor: "s1")),
            .init(json: pageJSON(["a2"])),
        ])
        var query = Components.Schemas.SmartSearchDto()
        query.query = "beach"
        query.filter = .init()
        let assets = try await client(transport).searchSmartPages(query).all()
        XCTAssertEqual(assets.map(\.id), ["a1", "a2"])

        let sent = try await transport.sentJSON()
        XCTAssertEqual(sent[0]["query"] as? String, "beach")
        XCTAssertNil(sent[0]["cursor"])
        XCTAssertEqual(sent[1]["cursor"] as? String, "s1")
        let paths = await transport.requests.map(\.request.path)
        XCTAssertEqual(paths, ["/search/smart", "/search/smart"])
    }

    func testSequenceCanBeIteratedAgain() async throws {
        let transport = ScriptedTransport([
            .init(json: pageJSON(["a1"], nextCursor: "c1")),
            .init(json: pageJSON(["a2"])),
            .init(json: pageJSON(["a1"], nextCursor: "c1")),
            .init(json: pageJSON(["a2"])),
        ])
        let pages = client(transport).searchAssetPages()
        let first = try await pages.all().map(\.id)
        let second = try await pages.all().map(\.id)
        XCTAssertEqual(first, ["a1", "a2"])
        XCTAssertEqual(second, ["a1", "a2"])
        let sent = try await transport.sentJSON()
        XCTAssertNil(sent[2]["cursor"], "a new iteration starts from the first page")
    }

    func testPlainSearchFollowsNextPage() async throws {
        // No filter, orderBy or cursor: Immich pages this shape with nextPage, never nextCursor.
        let transport = ScriptedTransport([
            .init(json: pageJSON(["a1", "a2"], nextPage: "2")),
            .init(json: pageJSON(["a3"])),
        ])
        let assets = try await client(transport).searchAssetPages().all()
        XCTAssertEqual(assets.map(\.id), ["a1", "a2", "a3"])
        let sent = try await transport.sentJSON()
        XCTAssertEqual(sent.count, 2)
        XCTAssertNil(sent[0]["page"])
        XCTAssertEqual(sent[1]["page"] as? Int, 2)
    }

    func testPageNumberSequenceCanBeIteratedAgain() async throws {
        let transport = ScriptedTransport([
            .init(json: pageJSON(["a1"], nextPage: "2")),
            .init(json: pageJSON(["a2"])),
            .init(json: pageJSON(["a1"], nextPage: "2")),
            .init(json: pageJSON(["a2"])),
        ])
        let pages = client(transport).searchAssetPages(.init(size: 1))
        let first = try await pages.all().map(\.id)
        let second = try await pages.all().map(\.id)
        XCTAssertEqual(first, ["a1", "a2"])
        XCTAssertEqual(second, ["a1", "a2"])
        let sent = try await transport.sentJSON()
        XCTAssertNil(sent[2]["page"], "a new iteration starts from the first page")
        XCTAssertEqual(sent[3]["page"] as? Int, 2)
    }

    func testSmartSearchFilterOnePageOnOlderServers() async throws {
        // Immich v3.2 to v3.x answer smart search with filter set with the first page and no next token.
        let transport = ScriptedTransport([.init(json: pageJSON(["a1"]))])
        var query = Components.Schemas.SmartSearchDto()
        query.query = "beach"
        query.filter = .init()
        let assets = try await client(transport).searchSmartPages(query).all()
        XCTAssertEqual(assets.map(\.id), ["a1"])
        let count = await transport.requests.count
        XCTAssertEqual(count, 1)
    }
}

final class DownloadTests: XCTestCase {
    var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("immich-dl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func client(_ transport: ScriptedTransport) -> Client {
        Client(serverURL: URL(string: "https://photos.example.com")!, apiKey: "k", transport: transport)
    }

    func leftovers() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".part") }
    }

    func testThumbnail() async throws {
        let bytes = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let transport = ScriptedTransport([.init(contentType: "image/webp", body: HTTPBody(bytes))])
        let data = try await client(transport).assetThumbnail(id: "a1", size: .preview)
        XCTAssertEqual(data, bytes)
        let path = await transport.requests.first?.request.path
        XCTAssertEqual(path, "/assets/a1/thumbnail?size=preview")
    }

    func testThumbnailTooLargeThrows() async throws {
        let transport = ScriptedTransport([.init(contentType: "image/jpeg", body: HTTPBody(Data(count: 100)))])
        do {
            _ = try await client(transport).assetThumbnail(id: "a1", maxBytes: 10)
            XCTFail("expected a too-many-bytes error")
        } catch {
            XCTAssertFalse(error is ImmichError, "size limit should not look like a status error")
            XCTAssertTrue(String(describing: error).contains("maximum allowed 10 bytes"), "\(error)")
        }
    }

    func testThumbnailMissingThrowsStatus() async throws {
        let transport = ScriptedTransport([.init(status: .notFound, body: HTTPBody(#"{"message":"Not found"}"#))])
        do {
            _ = try await client(transport).assetThumbnail(id: "a1")
            XCTFail("expected unexpectedStatus")
        } catch let error as ImmichError {
            XCTAssertEqual(error, .unexpectedStatus(404, operation: "viewAsset"))
        }
    }

    func testDownloadStreamsToFile() async throws {
        let chunks: [ArraySlice<UInt8>] = (0..<5).map { i in ArraySlice(repeating: UInt8(i), count: 1000) }
        let body = chunkedBody(chunks, length: .known(5000))
        let transport = ScriptedTransport([.init(contentType: "video/mp4", body: body)])
        let destination = directory.appendingPathComponent("clip.mp4")

        let written = try await client(transport).downloadAsset(id: "a1", to: destination, edited: true)
        XCTAssertEqual(written, 5000)
        let data = try Data(contentsOf: destination)
        XCTAssertEqual(data, Data(chunks.joined()))
        XCTAssertEqual(try leftovers(), [])
        let path = await transport.requests.first?.request.path
        XCTAssertEqual(path, "/assets/a1/original?edited=true")
    }

    func testDownloadFollowsUmask() async throws {
        // XCTest runs tests one at a time, so changing the process umask here doesn't race other tests.
        for (mask, expected) in [(mode_t(0o077), 0o600), (mode_t(0o022), 0o644)] {
            let old = umask(mask)
            defer { umask(old) }
            let transport = ScriptedTransport([.init(contentType: "image/jpeg", body: HTTPBody(Data("x".utf8)))])
            let destination = directory.appendingPathComponent("photo-\(expected).jpg")
            try await client(transport).downloadAsset(id: "a1", to: destination)
            let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
            let mode = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue & 0o777
            XCTAssertEqual(mode, expected, "umask \(String(mask, radix: 8))")
        }
    }

    func testDownloadReplacesExistingFile() async throws {
        let destination = directory.appendingPathComponent("photo.jpg")
        try Data("old contents that are longer".utf8).write(to: destination)
        let transport = ScriptedTransport([.init(contentType: "image/jpeg", body: HTTPBody(Data("new".utf8)))])
        try await client(transport).downloadAsset(id: "a1", to: destination)
        XCTAssertEqual(try Data(contentsOf: destination), Data("new".utf8))
        XCTAssertEqual(try leftovers(), [])
    }

    func testLongerThanAnnouncedIsFine() async throws {
        // URLSession reports the compressed length when a proxy gzips the response, then hands over more bytes.
        let destination = directory.appendingPathComponent("photo.jpg")
        let body = chunkedBody([ArraySlice<UInt8>(repeating: 2, count: 30)], length: .known(12))
        let transport = ScriptedTransport([.init(contentType: "image/jpeg", body: body)])
        let written = try await client(transport).downloadAsset(id: "a1", to: destination)
        XCTAssertEqual(written, 30)
        XCTAssertEqual(try Data(contentsOf: destination).count, 30)
    }

    func testRenameFailureThrowsAndCleansUp() async throws {
        // A non-empty directory at the destination makes rename(2) fail.
        let destination = directory.appendingPathComponent("taken")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: destination.appendingPathComponent("keep"))
        let transport = ScriptedTransport([.init(contentType: "image/jpeg", body: HTTPBody(Data("new".utf8)))])
        do {
            try await client(transport).downloadAsset(id: "a1", to: destination)
            XCTFail("expected a write error")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteUnknown)
            let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
            XCTAssertNotEqual(underlying?.code ?? 0, 0, "errno should be kept")
        }
        XCTAssertEqual(try leftovers(), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("keep").path))
    }

    func testShortDownloadKeepsOldFile() async throws {
        let destination = directory.appendingPathComponent("photo.jpg")
        try Data("old".utf8).write(to: destination)
        let body = chunkedBody([ArraySlice<UInt8>(repeating: 1, count: 10)], length: .known(20))
        let transport = ScriptedTransport([.init(contentType: "image/jpeg", body: body)])
        do {
            try await client(transport).downloadAsset(id: "a1", to: destination)
            XCTFail("expected IncompleteDownloadError")
        } catch let error as IncompleteDownloadError {
            XCTAssertEqual(error, IncompleteDownloadError(expected: 20, received: 10))
        }
        XCTAssertEqual(try Data(contentsOf: destination), Data("old".utf8))
        XCTAssertEqual(try leftovers(), [])
    }

    func testFailedStreamRemovesPartialFile() async throws {
        struct Boom: Error {}
        let stream = AsyncThrowingStream<ArraySlice<UInt8>, any Error> { continuation in
            continuation.yield(ArraySlice(repeating: 7, count: 100))
            continuation.finish(throwing: Boom())
        }
        let body = HTTPBody(stream, length: .unknown, iterationBehavior: .single)
        let transport = ScriptedTransport([.init(contentType: "video/mp4", body: body)])
        let destination = directory.appendingPathComponent("clip.mp4")
        do {
            try await client(transport).downloadAsset(id: "a1", to: destination)
            XCTFail("expected the stream error")
        } catch is Boom {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(try leftovers(), [])
    }

    func testDownloadStatusErrorWritesNothing() async throws {
        let transport = ScriptedTransport([.init(status: .forbidden, body: HTTPBody(#"{"message":"no"}"#))])
        let destination = directory.appendingPathComponent("photo.jpg")
        do {
            try await client(transport).downloadAsset(id: "a1", to: destination)
            XCTFail("expected unexpectedStatus")
        } catch let error as ImmichError {
            XCTAssertEqual(error, .unexpectedStatus(403, operation: "downloadAsset"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(try leftovers(), [])
    }
}
