import Foundation
import HTTPTypes
import OpenAPIRuntime
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import Immich

private let assetLine = #"{"type":"AssetV2","data":{},"ack":"AssetV2|1"}"#
private let completeLine = #"{"type":"SyncCompleteV1","data":{},"ack":"SyncCompleteV1|9"}"#

/// Reads `stream` to the end and returns the events, plus the error that stopped it, if any.
private func collect(_ stream: SyncStream) async -> (events: [SyncEvent], error: (any Error)?) {
    var events: [SyncEvent] = []
    do {
        for try await event in stream { events.append(event) }
    } catch {
        return (events, error)
    }
    return (events, nil)
}

/// `text` as a body that arrives `size` bytes at a time.
private func slicedBody(_ text: String, size: Int) -> HTTPBody {
    let bytes = Array(text.utf8)
    let chunks = stride(from: 0, to: bytes.count, by: size).map { bytes[$0..<Swift.min($0 + size, bytes.count)] }
    return chunkedBody(chunks, length: .unknown)
}

private struct NamedAsset: Decodable {
    var id: String
    var originalFileName: String
}

private func streamReply(_ body: HTTPBody) -> ScriptedTransport.Reply {
    .init(contentType: "application/jsonlines+json", body: body)
}

final class SyncStreamTests: XCTestCase {
    func client(_ transport: ScriptedTransport) -> Client {
        Client(
            serverURL: URL(string: "https://photos.example.com")!, accessToken: "session-token", transport: transport)
    }

    func testReadsLinesAndStopsAtComplete() async throws {
        let text =
            #"{"type":"AuthUserV1","data":{"id":"u1"},"ack":"AuthUserV1|1"}"# + "\n" + "\n"
            + #"{"type":"AssetV2","data":{"id":"a1","originalFileName":"x.jpg"},"ack":"AssetV2|2"}"# + "\r\n"
            + #"{"type":"SyncCompleteV1","data":{},"ack":"SyncCompleteV1|3"}"# + "\n"
            + #"{"type":"AssetV2","data":{},"ack":"AssetV2|after"}"# + "\n"
        // Whole, and split so lines and the CRLF fall across chunks.
        for (name, body) in [("whole", HTTPBody(text)), ("7-byte chunks", slicedBody(text, size: 7))] {
            let transport = ScriptedTransport([streamReply(body)])
            let (events, error) = await collect(client(transport).syncStream([.authUsersV1, .assetsV2]))
            XCTAssertNil(error, name)
            XCTAssertEqual(events.map(\.typeName), ["AuthUserV1", "AssetV2", "SyncCompleteV1"], name)
            XCTAssertEqual(events.map(\.ack), ["AuthUserV1|1", "AssetV2|2", "SyncCompleteV1|3"], name)
            guard events.count == 3 else { continue }
            XCTAssertEqual(events[1].type, .assetV2, name)
            XCTAssertEqual(events[2].type, .syncCompleteV1, name)

            let asset = try events[1].decode(NamedAsset.self)
            XCTAssertEqual(asset.id, "a1", name)
            XCTAssertEqual(asset.originalFileName, "x.jpg", name)

            let requests = await transport.requests
            XCTAssertEqual(requests.count, 1, name)
            let request = try XCTUnwrap(requests.first, name)
            XCTAssertEqual(request.request.method, .post, name)
            XCTAssertEqual(request.request.path, "/sync/stream", name)
            XCTAssertEqual(request.request.headerFields[.authorization], "Bearer session-token", name)
            let sent = try JSONDecoder().decode(
                Components.Schemas.SyncStreamDto.self, from: try XCTUnwrap(request.body, name))
            XCTAssertEqual(sent, .init(types: [.authUsersV1, .assetsV2]), name)
        }
    }

    func testReset() async throws {
        let transport = ScriptedTransport([
            streamReply(HTTPBody(#"{"type":"SyncResetV1","data":{},"ack":"SyncResetV1|reset"}"#))
        ])
        let (events, error) = await collect(client(transport).syncStream([], options: .init(reset: true)))
        XCTAssertNil(error)
        XCTAssertEqual(events.map(\.type), [.syncResetV1])
        let bodies = await transport.bodies
        let sent = try JSONDecoder().decode(Components.Schemas.SyncStreamDto.self, from: try XCTUnwrap(bodies.first))
        XCTAssertEqual(sent, .init(reset: true, types: []))
    }

    func testIncomplete() async throws {
        let cases: [(String, String, Int)] = [
            ("no complete", assetLine + "\n", 1),
            ("cut mid line", assetLine + "\n" + #"{"type":"Asse"#, 1),
            ("last line without newline", assetLine + "\n" + #"{"type":"AssetV2","data":{},"ack":"AssetV2|2"}"#, 2),
            ("empty", "", 0),
        ]
        for (name, text, count) in cases {
            let transport = ScriptedTransport([streamReply(HTTPBody(text))])
            var iterator = client(transport).syncStream([.assetsV2]).makeAsyncIterator()
            var events: [SyncEvent] = []
            do {
                while let event = try await iterator.next() { events.append(event) }
                XCTFail("\(name): no error")
            } catch let error as ImmichSyncError {
                XCTAssertEqual(error.code, .incomplete, name)
                XCTAssertNil(error.underlyingError, name)
            }
            XCTAssertEqual(events.count, count, name)
            let after = try await iterator.next()
            XCTAssertNil(after, "\(name): iteration ends after an error")
        }
    }

    func testAPIError() async throws {
        let transport = ScriptedTransport([
            .init(
                status: .forbidden,
                body: HTTPBody(#"{"message":"Sync endpoints cannot be used with API keys","statusCode":403}"#))
        ])
        let (events, error) = await collect(client(transport).syncStream([.assetsV2]))
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(error as? ImmichError, .unexpectedStatus(403, operation: "getSyncStream"))
    }

    func testLineTooLong() async throws {
        let long =
            #"{"type":"AssetV2","data":{"x":""# + String(repeating: "a", count: 200 << 10) + #""},"ack":"AssetV2|1"}"#
        let text = long + "\n" + completeLine + "\n"

        for (name, body) in [("whole", HTTPBody(text)), ("64 KiB chunks", slicedBody(text, size: 64 << 10))] {
            let transport = ScriptedTransport([streamReply(body)])
            let (events, error) = await collect(
                client(transport).syncStream([], options: .init(maxLineSize: 100 << 10)))
            XCTAssertTrue(events.isEmpty, name)
            XCTAssertEqual((error as? ImmichSyncError)?.code, .lineTooLong, name)
        }

        // The default limit takes it, across many chunks.
        let transport = ScriptedTransport([streamReply(slicedBody(text, size: 64 << 10))])
        let (events, error) = await collect(client(transport).syncStream([]))
        XCTAssertNil(error)
        XCTAssertEqual(events.count, 2)
        XCTAssertGreaterThan(events.first?.json.count ?? 0, 200 << 10)
    }

    func testLineOfExactlyMaxLineSize() async throws {
        let exact = #"{"type":"SyncCompleteV1","data":{},"ack":"x"}"#
        // A CRLF line of exactly maxLineSize bytes fits.
        let fits = ScriptedTransport([streamReply(HTTPBody(exact + "\r\n"))])
        let (events, error) = await collect(
            client(fits).syncStream([], options: .init(maxLineSize: exact.utf8.count)))
        XCTAssertNil(error)
        XCTAssertEqual(events.count, 1)

        // One byte more doesn't.
        let over = ScriptedTransport([streamReply(HTTPBody(exact + " \r\n"))])
        let (_, overError) = await collect(
            client(over).syncStream([], options: .init(maxLineSize: exact.utf8.count)))
        XCTAssertEqual((overError as? ImmichSyncError)?.code, .lineTooLong)
    }

    func testBadLines() async throws {
        for (name, line) in [("not json", "hello\n"), ("no type", #"{"data":{},"ack":"x"}"# + "\n")] {
            let transport = ScriptedTransport([streamReply(HTTPBody(line + completeLine + "\n"))])
            let (events, error) = await collect(client(transport).syncStream([]))
            XCTAssertTrue(events.isEmpty, name)
            XCTAssertEqual((error as? ImmichSyncError)?.code, .invalidLine, name)
        }
    }

    func testConnectionDropped() async throws {
        // The body read fails partway, and the half line read so far is dropped.
        let stream = AsyncThrowingStream<ArraySlice<UInt8>, any Error> { continuation in
            continuation.yield(ArraySlice((assetLine + "\n" + #"{"type":"AssetV2","da"#).utf8))
            continuation.finish(throwing: URLError(.networkConnectionLost))
        }
        let body = HTTPBody(stream, length: .unknown, iterationBehavior: .single)
        let transport = ScriptedTransport([streamReply(body)])
        let (events, error) = await collect(client(transport).syncStream([]))
        XCTAssertEqual(events.map(\.ack), ["AssetV2|1"])
        let syncError = try XCTUnwrap(error as? ImmichSyncError, "\(String(describing: error))")
        XCTAssertEqual(syncError.code, .incomplete)
        XCTAssertEqual((syncError.underlyingError as? URLError)?.code, .networkConnectionLost)
    }

    func testAckOfAnotherType() async throws {
        let text =
            #"{"type":"AlbumAssetCreateV2","data":{"id":"a"},"ack":"AlbumAssetBackfillV2|c1|u1"}"# + "\n"
            + #"{"type":"SyncAckV1","data":{},"ack":"AlbumAssetBackfillV2|c1|complete"}"# + "\n"
            + completeLine
        let transport = ScriptedTransport([streamReply(HTTPBody(text))])
        var acks = SyncAcks()
        for try await event in client(transport).syncStream([.albumAssetsV2]) {
            acks.add(event.ack)
        }
        XCTAssertEqual(acks.values, ["AlbumAssetBackfillV2|c1|complete", "SyncCompleteV1|9"])
    }

    func testCancelledBeforeStart() async throws {
        let transport = ScriptedTransport([streamReply(HTTPBody(completeLine + "\n"))])
        let stream = client(transport).syncStream([])
        let task = Task { () -> Int in
            withUnsafeCurrentTask { $0?.cancel() }
            var count = 0
            for try await _ in stream { count += 1 }
            return count
        }
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {}
        let count = await transport.requests.count
        XCTAssertEqual(count, 0)
    }

    func testCancelledWhileReading() async throws {
        let text = assetLine + "\n" + #"{"type":"AssetV2","data":{},"ack":"AssetV2|2"}"# + "\n" + completeLine + "\n"
        let transport = ScriptedTransport([streamReply(HTTPBody(text))])
        let stream = client(transport).syncStream([])
        let task = Task { () -> [String] in
            var acks: [String] = []
            for try await event in stream {
                acks.append(event.ack)
                withUnsafeCurrentTask { $0?.cancel() }
            }
            return acks
        }
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {}
    }

    func testEachIterationOpensAStream() async throws {
        let transport = ScriptedTransport([
            streamReply(HTTPBody(completeLine + "\n")),
            streamReply(HTTPBody(completeLine + "\n")),
        ])
        let stream = client(transport).syncStream([.assetsV2])
        let first = await collect(stream)
        let second = await collect(stream)
        XCTAssertEqual(first.events.count, 1)
        XCTAssertEqual(second.events.count, 1)
        let count = await transport.requests.count
        XCTAssertEqual(count, 2)
    }

    func testGeneratedInitHasNoBody() async throws {
        let transport = ScriptedTransport([streamReply(HTTPBody(completeLine + "\n"))])
        let plain = Client(
            serverURL: URL(string: "https://photos.example.com/api")!, configuration: ImmichAPI.configuration,
            transport: transport)
        let (_, error) = await collect(plain.syncStream([]))
        XCTAssertEqual((error as? ImmichSyncError)?.code, .noResponseBody)
    }

    func testDecodeGeneratedType() throws {
        let line = """
            {"type":"AssetV2","ack":"AssetV2|2","data":{"id":"a1","ownerId":"u1","originalFileName":"x.jpg",\
            "thumbhash":null,"checksum":"c2hh","fileCreatedAt":"2026-01-02T03:04:05Z",\
            "fileModifiedAt":"2026-01-02T03:04:05.000Z","createdAt":"2026-01-02T03:04:05.123Z",\
            "localDateTime":"2026-01-02T03:04:05.000Z","duration":null,"type":"IMAGE","deletedAt":null,\
            "isFavorite":true,"visibility":"timeline","livePhotoVideoId":null,"stackId":null,"libraryId":null,\
            "width":16,"height":12,"isEdited":false}}
            """
        let event = try SyncEvent(line: ArraySlice(line.utf8))
        XCTAssertEqual(event.type, .assetV2)
        XCTAssertEqual(event.ack, "AssetV2|2")
        let asset = try event.decode(Components.Schemas.SyncAssetV2.self)
        XCTAssertEqual(asset.id, "a1")
        XCTAssertEqual(asset._type, .image)
        XCTAssertEqual(asset.visibility, .timeline)
        XCTAssertTrue(asset.isFavorite)
        XCTAssertNil(asset.thumbhash)
        XCTAssertEqual(asset.width, 16)
        let dates = ImmichDateTranscoder()
        XCTAssertEqual(asset.createdAt, try dates.decode("2026-01-02T03:04:05.123Z"))
        XCTAssertEqual(asset.fileCreatedAt, try dates.decode("2026-01-02T03:04:05Z"))
        XCTAssertEqual(asset.fileModifiedAt, try dates.decode("2026-01-02T03:04:05.000Z"))

        XCTAssertThrowsError(try event.decode(Components.Schemas.SyncAssetDeleteV1.self))
        XCTAssertNil(SyncEvent(typeName: "SomethingV9", ack: "", json: Data()).type)
    }

    func testSyncAcks() {
        var acks = SyncAcks()
        XCTAssertTrue(acks.isEmpty)
        XCTAssertEqual(acks.values, [])
        for ack in [
            "AuthUserV1|1",
            "AssetV2|2",
            "",
            "AssetV2|3",
            "AlbumAssetBackfillV1|c1|a9",
            "AlbumAssetBackfillV1|c1|complete",
            "SyncPendingResetV1|AssetOcrV1",
            "SyncPendingResetV1|PeopleV1",
            "SyncPendingResetV1|AssetOcrV1",
            "AssetV2|4",
            "SyncCompleteV1|5",
        ] {
            acks.add(ack)
        }
        let want = [
            "AuthUserV1|1",
            "AssetV2|4",
            "AlbumAssetBackfillV1|c1|complete",
            "SyncPendingResetV1|AssetOcrV1",
            "SyncPendingResetV1|PeopleV1",
            "SyncCompleteV1|5",
        ]
        XCTAssertEqual(acks.values, want)
        XCTAssertEqual(acks.count, want.count)
        XCTAssertEqual(SyncAcks(want), acks)

        // A reset also drops pending resets added before it.
        acks.add("SyncResetV1|reset")
        XCTAssertEqual(acks.values, ["SyncResetV1|reset"])
        XCTAssertEqual(acks.count, 1)

        acks.removeAll()
        XCTAssertTrue(acks.isEmpty)
        acks.add("AssetV2|9")
        XCTAssertEqual(acks.values, ["AssetV2|9"])
    }

    func testAckSync() async throws {
        let transport = ScriptedTransport([
            .init(status: .noContent, body: HTTPBody()),
            .init(status: .noContent, body: HTTPBody()),
            .init(status: .badRequest, body: HTTPBody(#"{"message":"Invalid ack type: Nope","statusCode":400}"#)),
        ])
        let client = self.client(transport)
        func sent() async throws -> [[String]] {
            try await transport.bodies.map {
                try JSONDecoder().decode(Components.Schemas.SyncAckSetDto.self, from: $0).acks
            }
        }

        var acks = SyncAcks()
        try await client.ackSync(&acks)
        var count = await transport.requests.count
        XCTAssertEqual(count, 0, "empty acks send nothing")

        acks.add("AssetV2|1")
        acks.add("AssetV2|2")
        try await client.ackSync(&acks)
        XCTAssertTrue(acks.isEmpty)
        let first = await transport.requests.first?.request
        XCTAssertEqual(first?.method, .post)
        XCTAssertEqual(first?.path, "/sync/ack")
        XCTAssertEqual(first?.headerFields[.authorization], "Bearer session-token")
        var bodies = try await sent()
        XCTAssertEqual(bodies, [["AssetV2|2"]])

        acks.add("SyncPendingResetV1|AssetOcrV1")
        acks.add("SyncResetV1|reset")
        try await client.ackSync(&acks)
        bodies = try await sent()
        XCTAssertEqual(bodies.last, ["SyncResetV1|reset"])

        acks.add("Nope|1")
        do {
            try await client.ackSync(&acks)
            XCTFail("expected unexpectedStatus")
        } catch let error as ImmichError {
            XCTAssertEqual(error, .unexpectedStatus(400, operation: "sendSyncAck"))
        }
        XCTAssertEqual(acks.values, ["Nope|1"], "a failed ackSync keeps the acks")
        count = await transport.requests.count
        XCTAssertEqual(count, 3)
    }
}
