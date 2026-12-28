import Foundation
import HTTPTypes
import Immich
import OpenAPIRuntime
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

import ImmichAsyncHTTPClient

/// Runs uploads, downloads and a resumed download through ImmichAsyncHTTPClientTransport against a real, empty Immich
/// server:
///
///     IMMICH_TEST_URL=http://127.0.0.1:2283 swift test --filter IntegrationTests
///
/// It signs up the admin user if the server has none, so never point it at a server you care about.
final class IntegrationTests: XCTestCase {
    static let email = "admin@example.com"
    static let password = "integration-test-password"

    func testStreamingThroughAsyncHTTPClient() async throws {
        guard let raw = ProcessInfo.processInfo.environment["IMMICH_TEST_URL"], let url = URL(string: raw) else {
            throw XCTSkip("IMMICH_TEST_URL not set")
        }
        let transport = ImmichAsyncHTTPClientTransport()

        let anonymous = Client(serverURL: url, transport: transport)
        let ping = try await anonymous.pingServer().ok.body.json
        XCTAssertEqual(ping.res, "pong")
        let signup = try await anonymous.signUpAdmin(
            body: .json(.init(email: Self.email, name: "Admin", password: Self.password)))
        switch signup {
        case .created: break
        case .undocumented(statusCode: 400, _): break  // already there on a rerun, or from the main package's tests
        default: XCTFail("admin sign-up: \(signup)")
        }
        let login = try await anonymous.login(body: .json(.init(email: Self.email, password: Self.password)))
            .created.body.json
        let session = Client(serverURL: url, accessToken: login.accessToken, transport: transport)
        let key = try await session.createApiKey(
            body: .json(.init(name: "asynchttpclient test", permissions: [.all]))
        ).created.body.json
        let client = Client(serverURL: url, apiKey: key.secret, transport: transport)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ahc-it-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // Random bytes, so each run uploads a new file. Immich can't transcode them, so playback serves the original.
        let video = Data((0..<(6 << 20) + 333).map { _ in UInt8.random(in: 0...255) })
        let file = directory.appendingPathComponent("streaming.mp4")
        try video.write(to: file)

        let uploads = TimedLog<Client.UploadProgress>()
        let up = try await client.uploadAsset(fileURL: file) { uploads.record($0) }
        XCTAssertFalse(up.isDuplicate)
        addTeardownBlock { _ = try? await client.deleteAssets(body: .json(.init(force: true, ids: [up.id]))) }
        let total = Int64(video.count)
        XCTAssertEqual(uploads.all.last?.value, .init(bytesSent: total, totalBytes: total))
        XCTAssertGreaterThan(uploads.all.count, 3, "upload progress came in one go")
        XCTAssertEqual(uploads.all.map(\.value.bytesSent), uploads.all.map(\.value.bytesSent).sorted())
        let again = try await client.uploadAsset(fileURL: file)
        XCTAssertTrue(again.isDuplicate)

        let copy = directory.appendingPathComponent("copy.mp4")
        let downloads = TimedLog<Client.DownloadProgress>()
        let downloaded = try await client.downloadAsset(id: up.id, to: copy) { downloads.record($0) }
        XCTAssertEqual(downloaded, total)
        XCTAssertEqual(try Data(contentsOf: copy), video)
        XCTAssertEqual(downloads.all.last?.value, .init(bytesReceived: total, totalBytes: total))
        XCTAssertGreaterThan(downloads.all.count, 3, "download progress came in one go")

        let played = directory.appendingPathComponent("played.mp4")
        let playedSize = try await client.downloadVideoPlayback(id: up.id, to: played)
        XCTAssertEqual(playedSize, total)
        XCTAssertEqual(try Data(contentsOf: played), video)

        // Cut the first resumable download off after 1 MiB, then resume it with a Range request.
        let cut = CutAfter(base: transport, bytes: 1 << 20)
        let cutClient = Client(serverURL: url, apiKey: key.secret, transport: cut)
        let resumed = directory.appendingPathComponent("resumed.mp4")
        do {
            try await cutClient.resumableDownload(id: up.id, to: resumed)
            XCTFail("cut-off download succeeded")
        } catch {}
        let have = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: resumed.path + ".part")[.size] as? NSNumber
        ).int64Value
        XCTAssertGreaterThan(have, 0)
        XCTAssertLessThanOrEqual(have, 1 << 20)
        let resumeLog = TimedLog<Client.DownloadProgress>()
        let resumedSize = try await cutClient.resumableDownload(id: up.id, to: resumed) { resumeLog.record($0) }
        XCTAssertEqual(resumedSize, total)
        XCTAssertEqual(try Data(contentsOf: resumed), video)
        let last = await cut.last
        XCTAssertEqual(last?.range, "bytes=\(have)-")
        XCTAssertEqual(last?.status, 206)
        XCTAssertGreaterThan(resumeLog.all.first?.value.bytesReceived ?? 0, have)
        XCTAssertEqual(resumeLog.all.last?.value, .init(bytesReceived: total, totalBytes: total))

        // The same through a shared link, with no credentials on the client.
        let link = try await client.createSharedLink(
            body: .json(.init(allowDownload: true, assetIds: [up.id], _type: .individual))
        ).created.body.json
        addTeardownBlock { _ = try? await client.removeSharedLink(path: .init(id: link.id)) }
        let linkCut = CutAfter(base: transport, bytes: 1 << 20)
        let linkClient = Client(serverURL: url, transport: linkCut)
        let shared = directory.appendingPathComponent("shared.mp4")
        do {
            try await linkClient.resumableDownload(id: up.id, to: shared, sharedLink: .key(link.key))
            XCTFail("cut-off shared link download succeeded")
        } catch {}
        let sharedHave = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: shared.path + ".part")[.size] as? NSNumber
        ).int64Value
        XCTAssertGreaterThan(sharedHave, 0)
        XCTAssertLessThanOrEqual(sharedHave, 1 << 20)
        let sharedSize = try await linkClient.resumableDownload(id: up.id, to: shared, sharedLink: .key(link.key))
        XCTAssertEqual(sharedSize, total)
        XCTAssertEqual(try Data(contentsOf: shared), video)
        let sharedLast = await linkCut.last
        XCTAssertEqual(sharedLast?.range, "bytes=\(sharedHave)-")
        XCTAssertEqual(sharedLast?.status, 206)

        let info = try await client.getAssetInfo(path: .init(id: up.id)).ok.body.json
        XCTAssertEqual(info.originalFileName, "streaming.mp4")
    }
}

/// Cuts off the first 200 response body after `bytes` bytes, and records the range and status of the last request.
actor CutAfter: ClientTransport {
    let base: any ClientTransport
    let bytes: Int
    private var done = false
    private(set) var last: (range: String?, status: Int)?

    init(base: any ClientTransport, bytes: Int) {
        self.base = base
        self.bytes = bytes
    }

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws
        -> (HTTPResponse, HTTPBody?)
    {
        let (response, responseBody) = try await base.send(request, body: body, baseURL: baseURL, operationID: operationID)
        last = (request.headerFields[.range], response.status.code)
        guard !done, response.status == .ok, let responseBody else { return (response, responseBody) }
        done = true
        let limit = bytes
        let stream = AsyncThrowingStream<ArraySlice<UInt8>, any Error> { continuation in
            let task = Task {
                var left = limit
                do {
                    for try await chunk in responseBody {
                        let part = chunk.prefix(left)
                        if !part.isEmpty { continuation.yield(ArraySlice(part)) }
                        left -= part.count
                        if left == 0 { break }
                    }
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (response, HTTPBody(stream, length: responseBody.length, iterationBehavior: .single))
    }
}
