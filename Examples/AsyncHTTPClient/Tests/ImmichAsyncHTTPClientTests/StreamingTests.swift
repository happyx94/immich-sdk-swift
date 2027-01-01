import Foundation
import HTTPTypes
import Immich
import OpenAPIRuntime
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import ImmichAsyncHTTPClient

/// Runs against scripts/stream_test_server.py. Skipped unless STREAM_TEST_SERVER is set to port A's base URL, for
/// example `http://127.0.0.1:8093`. CI also sets STREAM_TEST_REQUIRED=1 so a missing server fails.
final class StreamingTests: XCTestCase {
    static let size = 4 << 20
    static let mib = 1 << 20
    static let expected = Data((0..<size).map { UInt8($0 % 251) })

    private func serverURL() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        guard let value = env["STREAM_TEST_SERVER"], let url = URL(string: value) else {
            if env["STREAM_TEST_REQUIRED"] == "1" { XCTFail("STREAM_TEST_SERVER must be set") }
            throw XCTSkip("STREAM_TEST_SERVER not set")
        }
        return url
    }

    private func makeClient() throws -> Client {
        let transport = ImmichAsyncHTTPClientTransport()
        return Client(serverURL: try serverURL().appendingPathComponent("s"), apiKey: "k", transport: transport)
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ahc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    // MARK: Downloads

    func testDownloadProgressFollowsTheNetwork() async throws {
        let destination = try temporaryDirectory().appendingPathComponent("slow.bin")
        let log = TimedLog<Client.DownloadProgress>()
        let written = try await makeClient().downloadAsset(id: "slow", to: destination) { log.record($0) }
        XCTAssertEqual(written, Int64(Self.size))
        XCTAssertEqual(try Data(contentsOf: destination), Self.expected)

        let calls = log.all
        let end = try XCTUnwrap(calls.last)
        XCTAssertEqual(end.value, .init(bytesReceived: Int64(Self.size), totalBytes: Int64(Self.size)))
        XCTAssertEqual(calls.map(\.value.bytesReceived), calls.map(\.value.bytesReceived).sorted())
        // The server pauses 2 s after 1 MiB. A transport that streams reports that 1 MiB before the pause; one that
        // buffers reports everything at the end.
        let after = try XCTUnwrap(calls.firstIndex { $0.value.bytesReceived > Int64(Self.mib) })
        XCTAssertGreaterThan(after, 0, "no progress before the pause")
        guard after > 0 else { return }
        let before = calls[after - 1]
        XCTAssertGreaterThan(before.value.bytesReceived, 0)
        XCTAssertGreaterThan(calls[after].time - before.time, 1.5, "progress didn't arrive while the body was streaming")
    }

    func testResumeAfterADroppedConnection() async throws {
        let destination = try temporaryDirectory().appendingPathComponent("cut.bin")
        let client = try makeClient()
        do {
            try await client.resumableDownload(id: "cut", to: destination)
            XCTFail("a cut-off download succeeded")
        } catch {}
        let part = destination.path + ".part"
        let have = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: part)[.size] as? NSNumber).int64Value
        XCTAssertGreaterThan(have, 0, "nothing kept from the first attempt")
        XCTAssertLessThanOrEqual(have, Int64(Self.mib))

        let log = TimedLog<Client.DownloadProgress>()
        let size = try await client.resumableDownload(id: "cut", to: destination) { log.record($0) }
        XCTAssertEqual(size, Int64(Self.size))
        XCTAssertEqual(try Data(contentsOf: destination), Self.expected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: part))
        XCTAssertGreaterThan(log.all.first?.value.bytesReceived ?? 0, have, "the second attempt started over")
        XCTAssertEqual(log.all.last?.value, .init(bytesReceived: Int64(Self.size), totalBytes: Int64(Self.size)))
    }

    // MARK: Uploads

    func testUploadProgressFollowsTheNetwork() async throws {
        let total = 32 << 20
        let file = try temporaryDirectory().appendingPathComponent("big.mp4")
        try Data((0..<total).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: file)

        let log = TimedLog<Client.UploadProgress>()
        let result = try await makeClient().uploadAsset(fileURL: file, sendChecksum: false) { log.record($0) }
        XCTAssertFalse(result.isDuplicate)

        let calls = log.all
        XCTAssertEqual(calls.last?.value, .init(bytesSent: Int64(total), totalBytes: Int64(total)))
        XCTAssertEqual(calls.map(\.value.bytesSent), calls.map(\.value.bytesSent).sorted())
        // The server stops reading for 3 s after 1 MiB. Progress should stall there, short of the end, instead of
        // reaching the file size before anything is sent. The stall starts somewhere past 1 MiB, once the socket
        // buffers fill, so look for the longest gap among calls past 1 MiB and before the halfway mark.
        let first = try XCTUnwrap(calls.firstIndex { $0.value.bytesSent >= Int64(1 << 20) })
        var gap = (seconds: 0.0, before: Int64(0))
        for (a, b) in zip(calls[first...], calls[first...].dropFirst()) where a.value.bytesSent < Int64(total / 2) {
            if b.time - a.time > gap.seconds { gap = (b.time - a.time, a.value.bytesSent) }
        }
        print("upload stalled \(String(format: "%.1f", gap.seconds)) s at \(gap.before) of \(total) bytes")
        XCTAssertGreaterThan(gap.seconds, 2, "progress didn't stall in the first half while the server wasn't reading")
    }

    // MARK: Sync

    func testSyncEventsArriveWhileTheStreamIsOpen() async throws {
        let client = Client(
            serverURL: try serverURL().appendingPathComponent("s"), accessToken: "t",
            transport: ImmichAsyncHTTPClientTransport())
        let log = TimedLog<String>()
        for try await event in client.syncStream([.authUsersV1, .assetsV2]) {
            log.record(event.typeName)
        }
        let calls = log.all
        XCTAssertEqual(calls.map(\.value), ["AuthUserV1", "AssetV2", "SyncCompleteV1"])
        // The server pauses 2 s after the first line. A transport that streams hands that event over before the
        // pause; one that buffers hands everything over at the end.
        guard calls.count == 3 else { return }
        XCTAssertGreaterThan(calls[1].time - calls[0].time, 1.5, "the first event didn't arrive before the pause")
    }

    // MARK: Redirects

    private func echo(path: String, method: HTTPRequest.Method = .get, body: HTTPBody? = nil) async throws
        -> (status: Int, headers: [String: String])
    {
        let request = HTTPRequest(
            method: method, scheme: nil, authority: nil, path: path,
            headerFields: [
                .immichAPIKey: "k", .authorization: "Bearer t", .proxyAuthorization: "Basic p", .cookie: "c=1",
                .accept: "application/json",
            ])
        let (response, responseBody) = try await ImmichAsyncHTTPClientTransport().send(
            request, body: body, baseURL: try serverURL(), operationID: "probe")
        guard response.status == .ok else { return (response.status.code, [:]) }
        let data = try await Data(collecting: XCTUnwrap(responseBody), upTo: 1 << 20)
        return (200, try JSONDecoder().decode([String: String].self, from: data))
    }

    func testCrossOriginRedirectDropsCredentials() async throws {
        let (status, headers) = try await echo(path: "/cross")
        XCTAssertEqual(status, 200)
        XCTAssertEqual(headers["x-served-by"], "b")
        XCTAssertNil(headers["x-api-key"])
        XCTAssertNil(headers["authorization"])
        XCTAssertNil(headers["proxy-authorization"])
        XCTAssertNil(headers["cookie"])
        XCTAssertEqual(headers["accept"], "application/json")
    }

    func testSameOriginRedirectKeepsCredentials() async throws {
        let (status, headers) = try await echo(path: "/same")
        XCTAssertEqual(status, 200)
        XCTAssertEqual(headers["x-served-by"], "a")
        XCTAssertEqual(headers["x-api-key"], "k")
        XCTAssertEqual(headers["authorization"], "Bearer t")
    }

    func testRedirectLoopStops() async throws {
        do {
            _ = try await echo(path: "/loop")
            XCTFail("followed a redirect loop")
        } catch let error as TooManyRedirectsError {
            XCTAssertEqual(error.limit, 5)
        }
    }

    func testTemporaryRedirectResendsABodyThatCanBeReadAgain() async throws {
        let (status, headers) = try await echo(path: "/cross", method: .post, body: HTTPBody("hello"))
        XCTAssertEqual(status, 200)
        XCTAssertEqual(headers["x-method"], "POST")
        XCTAssertEqual(headers["x-received-bytes"], "5")
        XCTAssertNil(headers["x-api-key"])
    }

    func testTemporaryRedirectWithAOneShotBodyIsReturned() async throws {
        let stream = AsyncStream<ArraySlice<UInt8>> { continuation in
            continuation.yield(ArraySlice("hello".utf8))
            continuation.finish()
        }
        let body = HTTPBody(stream, length: .known(5), iterationBehavior: .single)
        let (status, _) = try await echo(path: "/same", method: .post, body: body)
        XCTAssertEqual(status, 307)
    }

    func testSeeOtherTurnsAPostIntoAGet() async throws {
        let (status, headers) = try await echo(path: "/see-other", method: .post, body: HTTPBody("hello"))
        XCTAssertEqual(status, 200)
        XCTAssertEqual(headers["x-method"], "GET")
        XCTAssertNil(headers["content-length"])
        XCTAssertEqual(headers["x-api-key"], "k")
    }
}

/// Progress values with the time each arrived.
final class TimedLog<Value: Sendable>: @unchecked Sendable {
    struct Entry {
        var time: TimeInterval
        var value: Value
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func record(_ value: Value) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        entries.append(Entry(time: now, value: value))
        lock.unlock()
    }

    var all: [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}
