import Foundation
import HTTPTypes
import OpenAPIRuntime
import XCTest

@testable import Immich

/// Serves in-memory data with `Range` and `If-Range` handling like Immich's file responses. The first `cuts`
/// answers are cut off partway through.
actor RangeTransport: ClientTransport {
    var data: Data
    var etag: String?
    var cuts: Int
    private(set) var requests: [HTTPRequest] = []

    init(data: Data, etag: String?, cuts: Int = 0) {
        self.data = data
        self.etag = etag
        self.cuts = cuts
    }

    func change(to data: Data, etag: String?) {
        self.data = data
        self.etag = etag
    }

    func send(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        requests.append(request)
        var response = HTTPResponse(status: .ok)
        response.headerFields[.contentType] = "video/mp4"
        if let etag { response.headerFields[.eTag] = etag }
        let size = data.count
        if cuts > 0 {
            cuts -= 1
            let half = ArraySlice(data.prefix(size / 2))
            let stream = AsyncThrowingStream<ArraySlice<UInt8>, any Error> { continuation in
                continuation.yield(ArraySlice(half))
                continuation.finish(throwing: URLError(.networkConnectionLost))
            }
            return (response, HTTPBody(stream, length: .known(Int64(size)), iterationBehavior: .single))
        }
        var start = 0
        if let range = request.headerFields[.range], range.hasPrefix("bytes="), range.hasSuffix("-"),
            let from = Int(range.dropFirst(6).dropLast()),
            request.headerFields[.ifRange] == nil || request.headerFields[.ifRange] == etag
        {
            guard from < size else {
                response.status = .init(code: 416)
                response.headerFields[.contentRange] = "bytes */\(size)"
                return (response, HTTPBody())
            }
            start = from
            response.status = .init(code: 206)
            response.headerFields[.contentRange] = "bytes \(from)-\(size - 1)/\(size)"
        }
        let rest = data.suffix(from: start)
        let chunks = stride(from: rest.startIndex, to: rest.endIndex, by: 100_000).map {
            ArraySlice(rest[$0..<Swift.min($0 + 100_000, rest.endIndex)])
        }
        return (response, chunkedBody(chunks, length: .known(Int64(rest.count))))
    }
}

func resumeData() -> Data {
    Data((0..<(2 << 20) + 777).map { UInt8(truncatingIfNeeded: $0 &* 7) })
}

extension DownloadTests {
    func rangeClient(_ transport: RangeTransport) -> Client {
        Client(serverURL: URL(string: "https://photos.example.com")!, apiKey: "k", transport: transport)
    }

    func checkResumeFile(_ url: URL, _ data: Data, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(try Data(contentsOf: url), data, file: file, line: line)
        for suffix in [".part", ".part.meta"] {
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: url.path + suffix), "\(suffix) left behind", file: file,
                line: line)
        }
    }

    func writePartial(
        _ url: URL, _ data: Data, key: String = "a1 original", validator: String, total: Int64?
    ) throws {
        try data.write(to: URL(fileURLWithPath: url.path + ".part"))
        try ResumeState.write(
            meta: URL(fileURLWithPath: url.path + ".part.meta"), key: key, validator: validator, total: total)
    }

    func testResumableDownloadFresh() async throws {
        let data = resumeData()
        let transport = RangeTransport(data: data, etag: "W/\"abc\"")
        let destination = directory.appendingPathComponent("a.mp4")
        let calls = DownloadCalls()
        let size = try await rangeClient(transport).resumableDownload(id: "a1", to: destination) { calls.record($0) }
        XCTAssertEqual(size, Int64(data.count))
        checkResumeFile(destination, data)
        checkDownloadProgress(calls.all, count: Int64(data.count), total: Int64(data.count))
        let request = await transport.requests[0]
        XCTAssertEqual(request.path, "/assets/a1/original")
        XCTAssertNil(request.headerFields[.range])
        XCTAssertEqual(request.headerFields[.acceptEncoding], "identity")
    }

    func testResumableDownloadResumes() async throws {
        let data = resumeData()
        let transport = RangeTransport(data: data, etag: "\"v1\"", cuts: 1)
        let destination = directory.appendingPathComponent("a.mp4")
        let client = rangeClient(transport)
        do {
            try await client.resumableDownload(id: "a1", to: destination)
            XCTFail("cut-off download succeeded")
        } catch {}
        let have = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: destination.path + ".part")[.size] as? NSNumber
        ).int64Value
        XCTAssertEqual(have, Int64(data.count / 2))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))

        let calls = DownloadCalls()
        let size = try await client.resumableDownload(id: "a1", to: destination) { calls.record($0) }
        XCTAssertEqual(size, Int64(data.count))
        checkResumeFile(destination, data)
        let request = await transport.requests[1]
        XCTAssertEqual(request.headerFields[.range], "bytes=\(have)-")
        XCTAssertEqual(request.headerFields[.ifRange], "\"v1\"")
        let all = calls.all
        XCTAssertGreaterThan(all.first?.bytesReceived ?? 0, have)
        XCTAssertEqual(all.last, .init(bytesReceived: Int64(data.count), totalBytes: Int64(data.count)))
        XCTAssertTrue(all.allSatisfy { $0.totalBytes == Int64(data.count) })
    }

    func testResumableDownloadChangedOnServer() async throws {
        let transport = RangeTransport(data: resumeData(), etag: "\"v1\"", cuts: 1)
        let destination = directory.appendingPathComponent("a.mp4")
        let client = rangeClient(transport)
        _ = try? await client.resumableDownload(id: "a1", to: destination)
        let changed = Data(repeating: 9, count: 1 << 20)
        await transport.change(to: changed, etag: "\"v2\"")
        let size = try await client.resumableDownload(id: "a1", to: destination)
        XCTAssertEqual(size, Int64(changed.count))
        checkResumeFile(destination, changed)
        let request = await transport.requests[1]
        XCTAssertEqual(request.headerFields[.ifRange], "\"v1\"")
    }

    func testResumableDownloadNoValidatorNotKept() async throws {
        let transport = RangeTransport(data: resumeData(), etag: nil, cuts: 1)
        let destination = directory.appendingPathComponent("a.mp4")
        _ = try? await rangeClient(transport).resumableDownload(id: "a1", to: destination)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path + ".part"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path + ".part.meta"))
    }

    func testResumableDownloadAlreadyComplete() async throws {
        let data = resumeData()
        let transport = RangeTransport(data: data, etag: "\"v1\"")
        let destination = directory.appendingPathComponent("a.mp4")
        try writePartial(destination, data, validator: "\"v1\"", total: Int64(data.count))
        let calls = DownloadCalls()
        let size = try await rangeClient(transport).resumableDownload(id: "a1", to: destination) { calls.record($0) }
        XCTAssertEqual(size, Int64(data.count))
        checkResumeFile(destination, data)
        XCTAssertEqual(calls.all, [.init(bytesReceived: size, totalBytes: size)])
        let count = await transport.requests.count
        XCTAssertEqual(count, 1)
    }

    func testResumableDownloadBadRangeStartsOver() async throws {
        let data = resumeData()
        var bogus = HTTPFields()
        bogus[.contentRange] = "bytes 0-9/\(data.count)"
        bogus[.eTag] = "\"v1\""
        let transport = ScriptedTransport([
            .init(status: .init(code: 206), contentType: "video/mp4", body: HTTPBody(data.prefix(10)), headers: bogus),
            .init(contentType: "video/mp4", body: HTTPBody(data)),
        ])
        let destination = directory.appendingPathComponent("a.mp4")
        try writePartial(destination, data.prefix(1000), validator: "\"v1\"", total: Int64(data.count))
        let size = try await client(transport).resumableDownload(id: "a1", to: destination)
        XCTAssertEqual(size, Int64(data.count))
        checkResumeFile(destination, data)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].request.headerFields[.range], "bytes=1000-")
        XCTAssertNil(requests[1].request.headerFields[.range])
    }

    func testResumableDownloadKeepsPartialOnServerError() async throws {
        let data = resumeData()
        let transport = ScriptedTransport([.init(status: .init(code: 503), body: HTTPBody("{}"))])
        let destination = directory.appendingPathComponent("a.mp4")
        try writePartial(destination, data.prefix(10), key: "a1 playback", validator: "\"v1\"", total: Int64(data.count))
        do {
            try await client(transport).resumableDownload(id: "a1", to: destination, source: .videoPlayback)
            XCTFail("503 succeeded")
        } catch ImmichError.unexpectedStatus(let status, let operation) {
            XCTAssertEqual(status, 503)
            XCTAssertEqual(operation, "playAssetVideo")
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: destination.path + ".part")), data.prefix(10))
        let path = await transport.requests.first?.request.path
        XCTAssertEqual(path, "/assets/a1/video/playback")
    }

    func testResumableDownloadIgnoresBadMeta() async throws {
        let data = resumeData()
        let transport = RangeTransport(data: data, etag: "\"v1\"")
        let destination = directory.appendingPathComponent("a.mp4")
        try data.prefix(100).write(to: URL(fileURLWithPath: destination.path + ".part"))
        try Data("something else\n".utf8).write(to: URL(fileURLWithPath: destination.path + ".part.meta"))
        try await rangeClient(transport).resumableDownload(id: "a1", to: destination)
        checkResumeFile(destination, data)
        let request = await transport.requests[0]
        XCTAssertNil(request.headerFields[.range])
    }

    func testResumableDownloadWithoutMiddlewareStartsOver() async throws {
        // The generated initializer has no range middleware, so the download starts from scratch.
        let data = resumeData()
        let transport = RangeTransport(data: data, etag: "\"v1\"")
        let client = Client(
            serverURL: URL(string: "https://photos.example.com/api")!, configuration: ImmichAPI.configuration,
            transport: transport)
        let destination = directory.appendingPathComponent("a.mp4")
        try writePartial(destination, data.prefix(1000), validator: "\"v1\"", total: Int64(data.count))
        let size = try await client.resumableDownload(id: "a1", to: destination)
        XCTAssertEqual(size, Int64(data.count))
        XCTAssertEqual(try Data(contentsOf: destination), data)
        let request = await transport.requests[0]
        XCTAssertNil(request.headerFields[.range])
    }

    func testDownloadVideoPlayback() async throws {
        let data = resumeData()
        let transport = RangeTransport(data: data, etag: "\"v1\"")
        let destination = directory.appendingPathComponent("v.mp4")
        let calls = DownloadCalls()
        let written = try await rangeClient(transport).downloadVideoPlayback(id: "v1", to: destination) {
            calls.record($0)
        }
        XCTAssertEqual(written, Int64(data.count))
        XCTAssertEqual(try Data(contentsOf: destination), data)
        XCTAssertEqual(try leftovers(), [])
        checkDownloadProgress(calls.all, count: Int64(data.count), total: Int64(data.count))
        let request = await transport.requests[0]
        XCTAssertEqual(request.path, "/assets/v1/video/playback")
        XCTAssertNil(request.headerFields[.range])

        let notVideo = ScriptedTransport([.init(status: .notFound, body: HTTPBody("{}"))])
        do {
            try await client(notVideo).downloadVideoPlayback(id: "p1", to: directory.appendingPathComponent("p.mp4"))
            XCTFail("404 succeeded")
        } catch ImmichError.unexpectedStatus(let status, let operation) {
            XCTAssertEqual(status, 404)
            XCTAssertEqual(operation, "playAssetVideo")
        }
    }

    func testContentRange() {
        XCTAssertEqual(ContentRange("bytes 0-9/10").map { [$0.start, $0.end, $0.size] }, [0, 9, 10])
        XCTAssertEqual(ContentRange("bytes 100-199/1000")?.start, 100)
        for bad in ["bytes 0-9/*", "bytes 5-4/10", "bytes 0-10/10", "items 0-9/10", "", "bytes 1-2"] {
            XCTAssertNil(ContentRange(bad), bad)
        }
        XCTAssertEqual(ContentRange.unsatisfiedSize("bytes */42"), 42)
        XCTAssertNil(ContentRange.unsatisfiedSize("bytes 0-1/2"))
    }

    func testResumeStateRejectsOversizedPartial() throws {
        let destination = directory.appendingPathComponent("a.mp4")
        try writePartial(destination, Data(count: 20), validator: "\"v1\"", total: 10)
        XCTAssertNil(
            ResumeState.read(
                part: URL(fileURLWithPath: destination.path + ".part"),
                meta: URL(fileURLWithPath: destination.path + ".part.meta"), key: "a1 original"))
        try writePartial(destination, Data(count: 5), validator: "\"v1\"", total: nil)
        XCTAssertEqual(
            ResumeState.read(
                part: URL(fileURLWithPath: destination.path + ".part"),
                meta: URL(fileURLWithPath: destination.path + ".part.meta"), key: "a1 original"),
            ResumeState(offset: 5, validator: "\"v1\"", total: nil))
    }

    func testResumableDownloadSharedLinkResumes() async throws {
        let data = resumeData()
        for (source, path) in [
            (Client.DownloadSource.original(), "/assets/a1/original"), (.videoPlayback, "/assets/a1/video/playback"),
        ] {
            let transport = RangeTransport(data: data, etag: "\"s1\"", cuts: 1)
            let destination = directory.appendingPathComponent("shared-\(path.count).mp4")
            let client = rangeClient(transport)
            do {
                try await client.resumableDownload(id: "a1", to: destination, source: source, sharedLink: .key("k1"))
                XCTFail("cut-off download succeeded")
            } catch {}
            let meta = try String(contentsOfFile: destination.path + ".part.meta", encoding: .utf8)
            XCTAssertFalse(meta.contains("k1"), meta)
            let size = try await client.resumableDownload(
                id: "a1", to: destination, source: source, sharedLink: .key("k1"))
            XCTAssertEqual(size, Int64(data.count))
            checkResumeFile(destination, data)
            let requests = await transport.requests
            XCTAssertEqual(requests.count, 2)
            for request in requests {
                XCTAssertEqual(request.path, path + "?key=k1")
            }
            XCTAssertEqual(requests[1].headerFields[.range], "bytes=\(data.count / 2)-")
            XCTAssertEqual(requests[1].headerFields[.ifRange], "\"s1\"")
        }
    }

    func testResumableDownloadSharedLinkSlug() async throws {
        let transport = RangeTransport(data: Data("hello".utf8), etag: "\"e\"")
        let destination = directory.appendingPathComponent("slug.jpg")
        try await rangeClient(transport).resumableDownload(
            id: "a1", to: destination, source: .original(edited: false), sharedLink: .slug("trip"))
        let request = await transport.requests[0]
        let query = Set((request.path ?? "").split(separator: "?").last?.split(separator: "&").map(String.init) ?? [])
        XCTAssertEqual(query, ["edited=false", "slug=trip"])
    }

    func testResumableDownloadPlainDoesNotResumeSharedPartial() async throws {
        // A link always gets the edited original, so its partial file isn't resumed without the link, and the other
        // way round. Playback is the same file either way.
        let data = resumeData()
        let transport = RangeTransport(data: data, etag: "\"v1\"")
        let destination = directory.appendingPathComponent("a.mp4")
        try writePartial(
            destination, data.prefix(1000), key: "a1 original shared", validator: "\"v1\"", total: Int64(data.count))
        try await rangeClient(transport).resumableDownload(id: "a1", to: destination)
        checkResumeFile(destination, data)
        let first = await transport.requests[0]
        XCTAssertNil(first.headerFields[.range])

        try writePartial(destination, data.prefix(1000), key: "a1 original", validator: "\"v1\"", total: Int64(data.count))
        try await rangeClient(transport).resumableDownload(id: "a1", to: destination, sharedLink: .slug("s"))
        let second = await transport.requests[1]
        XCTAssertNil(second.headerFields[.range])

        try writePartial(destination, data.prefix(1000), key: "a1 playback", validator: "\"v1\"", total: Int64(data.count))
        try await rangeClient(transport).resumableDownload(
            id: "a1", to: destination, source: .videoPlayback, sharedLink: .key("k"))
        checkResumeFile(destination, data)
        let third = await transport.requests[2]
        XCTAssertEqual(third.headerFields[.range], "bytes=1000-")
    }

    func testResumableDownloadOtherSourceStartsOver() async throws {
        // Same size and validator, but left by a playback download.
        let data = resumeData()
        let transport = RangeTransport(data: data, etag: "\"v1\"")
        let destination = directory.appendingPathComponent("a.mp4")
        try writePartial(destination, data.prefix(1000), key: "a1 playback", validator: "\"v1\"", total: Int64(data.count))
        try await rangeClient(transport).resumableDownload(id: "a1", to: destination)
        checkResumeFile(destination, data)
        let request = await transport.requests[0]
        XCTAssertNil(request.headerFields[.range])
    }

    func testResumableDownloadEncodedRangeStartsOver() async throws {
        let data = resumeData()
        var encoded = HTTPFields()
        encoded[.contentRange] = "bytes 1000-\(data.count - 1)/\(data.count)"
        encoded[.contentEncoding] = "gzip"
        encoded[.eTag] = "\"v1\""
        let transport = ScriptedTransport([
            .init(status: .init(code: 206), contentType: "video/mp4", body: HTTPBody("not the file"), headers: encoded),
            .init(contentType: "video/mp4", body: HTTPBody(data)),
        ])
        let destination = directory.appendingPathComponent("a.mp4")
        try writePartial(destination, data.prefix(1000), validator: "\"v1\"", total: Int64(data.count))
        let size = try await client(transport).resumableDownload(id: "a1", to: destination)
        XCTAssertEqual(size, Int64(data.count))
        checkResumeFile(destination, data)
        let count = await transport.requests.count
        XCTAssertEqual(count, 2)
    }

    func testResumableDownloadRefusesDirectoryPart() async throws {
        let transport = RangeTransport(data: resumeData(), etag: "\"v1\"")
        let destination = directory.appendingPathComponent("a.mp4")
        let part = URL(fileURLWithPath: destination.path + ".part")
        try FileManager.default.createDirectory(at: part, withIntermediateDirectories: false)
        try Data().write(to: part.appendingPathComponent("keep"))
        do {
            try await rangeClient(transport).resumableDownload(id: "a1", to: destination)
            XCTFail("wrote over a directory")
        } catch is NotARegularFileError {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: part.appendingPathComponent("keep").path))
    }
}
