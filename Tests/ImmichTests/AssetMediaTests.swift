import Foundation
import HTTPTypes
import OpenAPIRuntime
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import Immich

extension DownloadTests {
    private func mediaHeaders(etag: String) -> HTTPFields {
        var fields = HTTPFields()
        fields[.eTag] = etag
        fields[.lastModified] = "Mon, 28 Dec 2026 10:00:00 GMT"
        fields[.contentDisposition] = "inline; filename*=UTF-8''Caf%C3%A9%20one_thumbnail.webp"
        return fields
    }

    func testOpenOriginal() async throws {
        let bytes = Data("original bytes".utf8)
        let transport = ScriptedTransport([
            .init(contentType: "image/jpeg", body: HTTPBody(bytes), headers: mediaHeaders(etag: "W/\"e-1\""))
        ])
        let media = try await client(transport).openOriginal(id: "a1")
        let data = try await Data(collecting: media.body, upTo: 1 << 20)
        XCTAssertEqual(data, bytes)
        XCTAssertEqual(media.etag, "W/\"e-1\"")
        XCTAssertEqual(media.contentType, "image/jpeg")
        XCTAssertEqual(media.contentLength, Int64(bytes.count))
        XCTAssertEqual(media.fileName, "Café one_thumbnail.webp")
        XCTAssertEqual(media.lastModified, Date(timeIntervalSince1970: 1_798_452_000))
        let request = await transport.requests.first?.request
        XCTAssertEqual(request?.path, "/assets/a1/original")
        XCTAssertNil(request?.headerFields[.ifNoneMatch])
    }

    func testOpenOriginalOptions() async throws {
        let transport = ScriptedTransport([.init(contentType: "image/jpeg", body: HTTPBody(Data([1])))])
        let options = Client.DownloadOptions(
            edited: true, sharedLinkKey: "k-1", sharedLinkSlug: "my-slug", ifNoneMatch: "\"old\"")
        let media = try await client(transport).openOriginal(id: "a1", options: options)
        _ = try await Data(collecting: media.body, upTo: 1 << 20)
        XCTAssertNil(media.etag)
        XCTAssertNil(media.fileName)
        XCTAssertNil(media.lastModified)
        let first = await transport.requests.first?.request
        let request = try XCTUnwrap(first)
        let query = try queryItems(request.path)
        XCTAssertEqual(query["edited"], "true")
        XCTAssertEqual(query["key"], "k-1")
        XCTAssertEqual(query["slug"], "my-slug")
        XCTAssertEqual(request.headerFields[.ifNoneMatch], "\"old\"")
    }

    func testOpenSkipsEmptyOptions() async throws {
        let transport = ScriptedTransport([.init(contentType: "image/jpeg", body: HTTPBody(Data([1])))])
        let options = Client.DownloadOptions(sharedLinkKey: "", sharedLinkSlug: "", ifNoneMatch: "")
        let media = try await client(transport).openOriginal(id: "a1", options: options)
        _ = try await Data(collecting: media.body, upTo: 1 << 20)
        let first = await transport.requests.first?.request
        let request = try XCTUnwrap(first)
        XCTAssertEqual(request.path, "/assets/a1/original")
        XCTAssertNil(request.headerFields[.ifNoneMatch])
    }

    func testDefaultSessionHasNoCacheOrCookies() {
        let configuration = ImmichAPI.redirectSafeSession.configuration
        XCTAssertNil(configuration.urlCache)
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertFalse(configuration.httpShouldSetCookies)
    }

    func testAssetMediaInit() {
        let media = Client.AssetMedia(body: HTTPBody(Data([1, 2])), contentType: "image/png", etag: "\"x\"")
        XCTAssertEqual(media.contentType, "image/png")
        XCTAssertEqual(media.etag, "\"x\"")
        XCTAssertNil(media.fileName)
    }

    func testOpenNotModified() async throws {
        var fields = HTTPFields()
        fields[.eTag] = "W/\"e-2\""
        let options = Client.DownloadOptions(ifNoneMatch: "W/\"e-2\"")
        let calls = DownloadCalls()
        for which in 0..<3 {
            let transport = ScriptedTransport([.init(status: .notModified, body: HTTPBody(), headers: fields)])
            let c = client(transport)
            do {
                switch which {
                case 0: _ = try await c.openOriginal(id: "a1", options: options) { calls.record($0) }
                case 1: _ = try await c.openThumbnail(id: "a1", options: options) { calls.record($0) }
                default: _ = try await c.openVideoPlayback(id: "a1", options: options) { calls.record($0) }
                }
                XCTFail("call \(which) returned on a 304")
            } catch let error as NotModifiedError {
                XCTAssertEqual(error.etag, "W/\"e-2\"")
            }
            let sent = await transport.requests.first?.request.headerFields[.ifNoneMatch]
            XCTAssertEqual(sent, "W/\"e-2\"")
        }
        XCTAssertEqual(calls.all, [])
    }

    func testOpenThumbnail() async throws {
        let transport = ScriptedTransport([
            .init(contentType: "image/webp", body: HTTPBody(Data([1, 2]))),
            .init(contentType: "image/jpeg", body: HTTPBody(Data([3]))),
        ])
        let c = client(transport)
        _ = try await c.openThumbnail(id: "a1")
        let media = try await c.openThumbnail(
            id: "a1", size: .preview, options: .init(edited: false, sharedLinkSlug: "s"))
        XCTAssertEqual(media.contentType, "image/jpeg")
        let requests = await transport.requests.map(\.request)
        XCTAssertEqual(try queryItems(requests[0].path), ["size": "thumbnail"])
        XCTAssertEqual(try queryItems(requests[1].path), ["size": "preview", "edited": "false", "slug": "s"])
        XCTAssertTrue(requests[1].path?.hasPrefix("/assets/a1/thumbnail?") ?? false)
    }

    func testOpenVideoPlayback() async throws {
        let chunks: [ArraySlice<UInt8>] = (0..<6).map { i in ArraySlice(repeating: UInt8(i), count: 100_000) }
        let transport = ScriptedTransport([
            .init(contentType: "video/mp4", body: chunkedBody(chunks, length: .known(600_000)))
        ])
        let calls = DownloadCalls()
        let media = try await client(transport).openVideoPlayback(
            id: "v1", options: .init(edited: true, sharedLinkKey: "k")
        ) { calls.record($0) }
        XCTAssertEqual(calls.all, [], "no progress before the body is read")
        let data = try await Data(collecting: media.body, upTo: 1 << 20)
        XCTAssertEqual(data, Data(chunks.joined()))
        checkDownloadProgress(calls.all, count: 600_000, total: 600_000)
        let path = await transport.requests.first?.request.path
        XCTAssertEqual(path, "/assets/v1/video/playback?key=k")
    }

    func testOpenProgressShortBodyHasNoFinalCall() async throws {
        let chunks: [ArraySlice<UInt8>] = [ArraySlice(repeating: 1, count: 100)]
        let transport = ScriptedTransport([
            .init(contentType: "video/mp4", body: chunkedBody(chunks, length: .known(1_000_000)))
        ])
        let calls = DownloadCalls()
        let media = try await client(transport).openOriginal(id: "a1") { calls.record($0) }
        var count = 0
        for try await chunk in media.body { count += chunk.count }
        XCTAssertEqual(count, 100)
        XCTAssertEqual(calls.all, [])
    }

    func testOpenUnknownLengthFinalCall() async throws {
        let chunks: [ArraySlice<UInt8>] = [ArraySlice(repeating: 1, count: 100), ArraySlice(repeating: 2, count: 50)]
        let transport = ScriptedTransport([.init(contentType: "image/webp", body: chunkedBody(chunks, length: .unknown))])
        let calls = DownloadCalls()
        let media = try await client(transport).openThumbnail(id: "a1") { calls.record($0) }
        XCTAssertNil(media.contentLength)
        _ = try await Data(collecting: media.body, upTo: 1 << 20)
        XCTAssertEqual(calls.all, [.init(bytesReceived: 150, totalBytes: nil)])
    }

    func testOpenErrorStatus() async throws {
        let transport = ScriptedTransport([.init(status: .badRequest, body: HTTPBody("{}"))])
        do {
            _ = try await client(transport).openOriginal(id: "a1", options: .init(sharedLinkKey: "k"))
            XCTFail("returned on a 400")
        } catch ImmichError.unexpectedStatus(let status, let operation) {
            XCTAssertEqual(status, 400)
            XCTAssertEqual(operation, "downloadAsset")
        }
    }

    func testContentDispositionFileName() {
        let cases: [(String?, String?)] = [
            (nil, nil),
            ("inline", nil),
            ("inline; filename*=UTF-8''IMG_0001.HEIC", "IMG_0001.HEIC"),
            ("inline; filename*=UTF-8''a%2Fb.jpg", "b.jpg"),
            ("attachment; filename=\"plain.jpg\"", "plain.jpg"),
            ("attachment; filename=\"fallback.jpg\"; filename*=UTF-8''real.jpg", "real.jpg"),
            ("inline; filename=\"dir/evil.jpg\"", "evil.jpg"),
            ("inline; filename*=ISO-8859-1''x.jpg", nil),
            ("inline; filename*=UTF-8''IMG%20(1).jpg", "IMG (1).jpg"),
            ("inline; filename*=UTF-8''Bob's.jpg", "Bob's.jpg"),
            ("inline; filename*=UTF-8'en'x.jpg", "x.jpg"),
            ("inline; filename*=UTF-8''a%2F", nil),
            ("inline; filename*=UTF-8''..", nil),
        ]
        for (input, want) in cases {
            XCTAssertEqual(ContentDisposition.fileName(input), want, "\(input ?? "nil")")
        }
    }

    func testHTTPDate() {
        XCTAssertEqual(HTTPDate.parse("Mon, 28 Dec 2026 10:00:00 GMT"), Date(timeIntervalSince1970: 1_798_452_000))
        XCTAssertNil(HTTPDate.parse("yesterday"))
    }

    private func queryItems(_ path: String?) throws -> [String: String] {
        let components = try XCTUnwrap(URLComponents(string: try XCTUnwrap(path)))
        var items: [String: String] = [:]
        for item in components.queryItems ?? [] { items[item.name] = item.value }
        return items
    }
}
