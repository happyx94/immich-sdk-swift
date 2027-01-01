import Foundation
import HTTPTypes
import OpenAPIRuntime
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

import Immich

/// Runs against a real, empty Immich server:
///
///     IMMICH_TEST_URL=http://127.0.0.1:2283 swift test --filter IntegrationTests
///
/// It signs up the admin user if the server has none, so never point it at a server you care about.
/// .github/workflows/integration.yml starts one with Immich's docker compose file.
final class IntegrationTests: XCTestCase {
    static let email = "admin@example.com"
    static let password = "integration-test-password"

    /// A 16x12 JPEG with a random comment segment, so each run uploads a new file.
    static func testJPEG() -> Data {
        var jpeg = Data(base64Encoded: "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAYEBQYFBAYGBQYHBwYIChAKCgkJChQODwwQFxQYGBcUFhYaHSUfGhsjHBYWICwgIyYnKSopGR8tMC0oMCUoKSj/2wBDAQcHBwoIChMKChMoGhYaKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCj/wAARCAAMABADASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwCzRRRXwR9sf//Z")!
        let comment = (0..<32).map { _ in UInt8.random(in: 0x61...0x7a) }
        var segment: [UInt8] = [0xFF, 0xFE, 0x00, UInt8(comment.count + 2)]
        segment += comment
        jpeg.insert(contentsOf: segment, at: 2)  // right after SOI
        return jpeg
    }

    func testIntegration() async throws {
        guard let raw = ProcessInfo.processInfo.environment["IMMICH_TEST_URL"], let url = URL(string: raw) else {
            throw XCTSkip("IMMICH_TEST_URL not set")
        }

        let anonymous = Client(serverURL: url)
        let ping = try await anonymous.pingServer().ok.body.json
        XCTAssertEqual(ping.res, "pong")

        // First admin. A 400 means it already exists, which is fine on a rerun.
        let signup = try await anonymous.signUpAdmin(
            body: .json(.init(email: Self.email, name: "Admin", password: Self.password)))
        switch signup {
        case .created: break
        case .undocumented(statusCode: 400, _): break
        default: XCTFail("admin sign-up: \(signup)")
        }

        let login = try await anonymous.login(
            body: .json(.init(email: Self.email, password: Self.password))
        ).created.body.json

        let session = Client(serverURL: url, accessToken: login.accessToken)
        let key = try await session.createApiKey(
            body: .json(.init(name: "integration test", permissions: [.all]))
        ).created.body.json

        let client = Client(serverURL: url, apiKey: key.secret)

        let version = try await client.getServerVersion().ok.body.json
        print("server v\(version.major).\(version.minor).\(version.patch), client generated from \(ImmichAPI.version)")

        let me = try await client.getMyUser().ok.body.json
        XCTAssertEqual(me.email, Self.email)

        // Upload, then upload again to get a duplicate.
        let data = Self.testJPEG()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("integration.jpg")
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let up = try await client.uploadAsset(fileURL: file)
        XCTAssertFalse(up.isDuplicate)
        let again = try await client.uploadAsset(fileURL: file)
        XCTAssertTrue(again.isDuplicate)
        XCTAssertEqual(again.id, up.id)

        // Different bytes with the first file's checksum: the server answers from the header alone, which shows the
        // header is sent and used.
        let checksum = try await ImmichAPI.sha1Checksum(of: file)
        let other = Self.testJPEG()
        XCTAssertNotEqual(other, data)
        let byHeader = try await client.uploadAsset(
            data: other, filename: "other.jpg", createdAt: Date(), checksum: checksum)
        XCTAssertTrue(byHeader.isDuplicate)
        XCTAssertEqual(byHeader.id, up.id)

        // Without the header the server finds the duplicate itself after the upload.
        let noHeader = try await client.uploadAsset(fileURL: file, sendChecksum: false)
        XCTAssertTrue(noHeader.isDuplicate)
        XCTAssertEqual(noHeader.id, up.id)

        // uploadMissing skips the file the server has and sends only the new one.
        let newDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("integration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: newDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: newDirectory) }
        let newFile = newDirectory.appendingPathComponent("integration-new.jpg")
        let newData = Self.testJPEG()
        try newData.write(to: newFile)
        let progress = ProgressLog()
        let missing = await client.uploadMissing(
            fileURLs: [file, newFile], onResult: nil, onProgress: { progress.progress($0) })
        let newSize = Int64(newData.count)
        XCTAssertEqual(progress.last?.fileURL, newFile)
        XCTAssertEqual(progress.last?.file, .init(bytesSent: newSize, totalBytes: newSize))
        XCTAssertEqual(progress.last?.allBytesSent, newSize)
        XCTAssertEqual(progress.last?.allBytesQueued, newSize)
        guard case .alreadyOnServer(up.id, false) = missing[0].outcome else {
            return XCTFail("uploadMissing on the uploaded file: \(missing[0].outcome)")
        }
        guard case .uploaded(let newID) = missing[1].outcome, newID != up.id else {
            return XCTFail("uploadMissing on the new file: \(missing[1].outcome)")
        }
        addTeardownBlock {
            _ = try? await client.deleteAssets(body: .json(.init(force: true, ids: [newID])))
        }
        let newInfo = try await client.getAssetInfo(path: .init(id: newID)).ok.body.json
        XCTAssertEqual(newInfo.originalFileName, "integration-new.jpg")
        let rerun = await client.uploadMissing(fileURLs: [file, newFile])
        guard case .alreadyOnServer(up.id, false) = rerun[0].outcome,
            case .alreadyOnServer(newID, false) = rerun[1].outcome
        else {
            return XCTFail("second uploadMissing: \(rerun.map(\.outcome))")
        }

        // uploadDirectory walks a folder: the copy of integration.jpg in a subfolder is skipped, the new photo is
        // sent, and the hidden file and the text file are left out.
        let tree = newDirectory.appendingPathComponent("tree", isDirectory: true)
        try FileManager.default.createDirectory(
            at: tree.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: file, to: tree.appendingPathComponent("sub/copy.jpg"))
        try Self.testJPEG().write(to: tree.appendingPathComponent("dir-new.JPG"))
        try Self.testJPEG().write(to: tree.appendingPathComponent(".hidden.jpg"))
        try Data("x".utf8).write(to: tree.appendingPathComponent("notes.txt"))
        // A dry run of the same folder sends nothing: the new photo reads wouldUpload, the copy is found.
        let preview = try await client.dryRunUploadDirectory(at: tree, options: .init(recursive: true))
        XCTAssertEqual(preview.map(\.fileURL.lastPathComponent), ["dir-new.JPG", "copy.jpg"])
        guard preview.count == 2, case .wouldUpload = preview[0].outcome,
            case .alreadyOnServer(up.id, false) = preview[1].outcome
        else {
            return XCTFail("dryRunUploadDirectory: \(preview.map(\.outcome))")
        }
        let walked = try await client.uploadDirectory(at: tree, options: .init(recursive: true))
        for result in walked {
            if case .uploaded(let id) = result.outcome {
                addTeardownBlock {
                    _ = try? await client.deleteAssets(body: .json(.init(force: true, ids: [id])))
                }
            }
        }
        XCTAssertEqual(walked.map(\.fileURL.lastPathComponent), ["dir-new.JPG", "copy.jpg"])
        guard walked.count == 2, case .uploaded = walked[0].outcome,
            case .alreadyOnServer(up.id, false) = walked[1].outcome
        else {
            return XCTFail("uploadDirectory: \(walked.map(\.outcome))")
        }

        let info = try await client.getAssetInfo(path: .init(id: up.id)).ok.body.json
        XCTAssertEqual(info.originalFileName, "integration.jpg")
        XCTAssertEqual(info._type, .image)
        // The server stores the SHA-1 base64 encoded; it should match ours.
        let stored = try XCTUnwrap(Data(base64Encoded: info.checksum))
        XCTAssertEqual(stored.map { String(format: "%02x", $0) }.joined(), checksum)

        let album = try await client.createAlbum(
            body: .json(.init(albumName: "integration", assetIds: [up.id]))
        ).created.body.json
        let albums = try await client.getAllAlbums().ok.body.json
        XCTAssertTrue(albums.contains { $0.id == album.id && $0.assetCount == 1 }, "album not listed with 1 asset")

        let original = try await client.downloadAsset(path: .init(id: up.id)).ok.body.any
        let downloaded = try await Data(collecting: original, upTo: 10 << 20)
        XCTAssertEqual(downloaded, data)

        // Download to disk.
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("integration-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: copy) }
        let written = try await client.downloadAsset(id: up.id, to: copy)
        XCTAssertEqual(written, Int64(data.count))
        XCTAssertEqual(try Data(contentsOf: copy), data)

        // Again with progress.
        let calls = DownloadCalls()
        let withProgress = try await client.downloadAsset(id: up.id, to: copy) { calls.record($0) }
        XCTAssertEqual(withProgress, Int64(data.count))
        let lastCall = try XCTUnwrap(calls.all.last, "no download progress")
        XCTAssertEqual(lastCall.bytesReceived, Int64(data.count))
        XCTAssertTrue(lastCall.totalBytes == nil || lastCall.totalBytes == Int64(data.count), "\(lastCall)")

        // Two more assets, so paging one per page takes at least three pages.
        var ids = [up.id]
        for i in 0..<2 {
            let extra = try await client.uploadAsset(
                data: Self.testJPEG(), filename: "integration-\(i).jpg",
                createdAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(i)))
            XCTAssertFalse(extra.isDuplicate)
            ids.append(extra.id)
        }

        do {
            try await checkThumbnailsAndPaging(client, ids: ids)
        } catch {
            _ = try? await client.deleteAssets(body: .json(.init(force: true, ids: ids)))
            throw error
        }

        // A video, for playback and resumable downloads. The bytes are random, so Immich can't transcode it and
        // playback serves the original file.
        let video = Data((0..<(3 << 20) + 517).map { _ in UInt8.random(in: 0...255) })
        let videoUp = try await client.uploadAsset(data: video, filename: "integration.mp4", createdAt: Date())
        ids.append(videoUp.id)
        do {
            try await checkVideo(client, id: videoUp.id, photoID: up.id, video: video, url: url, apiKey: key.secret)
            try await checkOpen(
                client, anonymous: anonymous, photoID: up.id, otherID: ids[1], videoID: videoUp.id, photo: data,
                video: video, url: url)
            try await checkSync(client, session: session, photoID: up.id, videoID: videoUp.id)
        } catch {
            _ = try? await client.deleteAssets(body: .json(.init(force: true, ids: ids)))
            throw error
        }

        let deleted = try await client.deleteAssets(body: .json(.init(force: true, ids: ids)))
        guard case .noContent = deleted else { return XCTFail("delete: \(deleted)") }
    }

    func checkVideo(_ client: Client, id: String, photoID: String, video: Data, url: URL, apiKey: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("integration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let played = directory.appendingPathComponent("played.mp4")
        let calls = DownloadCalls()
        let written = try await client.downloadVideoPlayback(id: id, to: played) { calls.record($0) }
        XCTAssertEqual(written, Int64(video.count))
        XCTAssertEqual(try Data(contentsOf: played), video)
        XCTAssertEqual(calls.all.last?.bytesReceived, Int64(video.count))
        do {
            try await client.downloadVideoPlayback(id: photoID, to: directory.appendingPathComponent("photo.mp4"))
            XCTFail("playback of a photo succeeded")
        } catch ImmichError.unexpectedStatus(let status, _) {
            XCTAssertEqual(status, 404)
        }

        let resumedVideo = directory.appendingPathComponent("resumed-video.mp4")
        let size = try await client.resumableDownload(id: id, to: resumedVideo, source: .videoPlayback)
        XCTAssertEqual(size, Int64(video.count))
        XCTAssertEqual(try Data(contentsOf: resumedVideo), video)

        // Cut the first download of the original off partway, then resume it.
        let cut = CutTransport(base: ImmichAPI.defaultTransport(), after: 1 << 20)
        let cutClient = Client(serverURL: url, apiKey: apiKey, transport: cut)
        let resumed = directory.appendingPathComponent("resumed.mp4")
        do {
            try await cutClient.resumableDownload(id: id, to: resumed)
            XCTFail("cut-off download succeeded")
        } catch {}
        let have = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: resumed.path + ".part")[.size] as? NSNumber
        ).int64Value
        XCTAssertEqual(have, 1 << 20)
        let resumeCalls = DownloadCalls()
        let total = try await cutClient.resumableDownload(id: id, to: resumed) { resumeCalls.record($0) }
        XCTAssertEqual(total, Int64(video.count))
        XCTAssertEqual(try Data(contentsOf: resumed), video)
        let last = await cut.last
        XCTAssertEqual(last?.range, "bytes=\(have)-")
        XCTAssertEqual(last?.status, 206)
        XCTAssertEqual(resumeCalls.all.last, .init(bytesReceived: total, totalBytes: total))
        XCTAssertGreaterThan(resumeCalls.all.first?.bytesReceived ?? 0, have)
    }

    func checkOpen(
        _ client: Client, anonymous: Client, photoID: String, otherID: String, videoID: String, photo: Data,
        video: Data, url: URL
    ) async throws {
        // An ETag from one call makes the next one answer 304.
        let original = try await client.openOriginal(id: photoID)
        let got1 = try await Data(collecting: original.body, upTo: 64 << 20)
        XCTAssertEqual(got1, photo)
        let etag = try XCTUnwrap(original.etag, "no ETag on the original")
        XCTAssertTrue(original.fileName?.hasSuffix(".jpg") ?? false, "\(original.fileName ?? "nil")")
        XCTAssertNotNil(original.lastModified)
        do {
            _ = try await client.openOriginal(id: photoID, options: .init(ifNoneMatch: etag))
            XCTFail("original with its own ETag was sent again")
        } catch is NotModifiedError {}
        // An asset without edits serves the original when asked for the edited version.
        let edited = try await client.openOriginal(id: photoID, options: .init(edited: true, ifNoneMatch: "\"stale\""))
        let got2 = try await Data(collecting: edited.body, upTo: 64 << 20)
        XCTAssertEqual(got2, photo)

        let thumb = try await client.openThumbnail(id: photoID)
        let got3 = try await Data(collecting: thumb.body, upTo: 16 << 20)
        XCTAssertFalse(got3.isEmpty)
        XCTAssertTrue(thumb.fileName?.hasPrefix("integration_thumbnail.") ?? false, "\(String(describing: thumb.fileName))")
        XCTAssertTrue(thumb.contentType?.hasPrefix("image/") ?? false)
        do {
            _ = try await client.openThumbnail(id: photoID, options: .init(ifNoneMatch: try XCTUnwrap(thumb.etag)))
            XCTFail("thumbnail with its own ETag was sent again")
        } catch is NotModifiedError {}

        // Shared links: one by key that allows downloads, one by slug that doesn't. The client without credentials
        // gets in only through them.
        let slug = "sdk-swift-\(UUID().uuidString.lowercased())"
        let keyLink = try await client.createSharedLink(
            body: .json(.init(allowDownload: true, assetIds: [photoID, videoID], _type: .individual))
        ).created.body.json
        let slugLink = try await client.createSharedLink(
            body: .json(.init(allowDownload: false, assetIds: [photoID, videoID], slug: slug, _type: .individual))
        ).created.body.json
        // Remove the links whatever happens, then report the first failure.
        var failure: Error?
        do {
            let byKey = Client.DownloadOptions(sharedLinkKey: keyLink.key)
            let bySlug = Client.DownloadOptions(sharedLinkSlug: slug)

            let linked = try await anonymous.openOriginal(id: photoID, options: byKey)
            let got4 = try await Data(collecting: linked.body, upTo: 64 << 20)
            XCTAssertEqual(got4, photo)
            let calls = DownloadCalls()
            let played = try await anonymous.openVideoPlayback(id: videoID, options: bySlug) { calls.record($0) }
            let got5 = try await Data(collecting: played.body, upTo: 64 << 20)
            XCTAssertEqual(got5, video)
            XCTAssertEqual(calls.all.last?.bytesReceived, Int64(video.count))
            let linkedThumb = try await anonymous.openThumbnail(id: photoID, options: bySlug)
            let got6 = try await Data(collecting: linkedThumb.body, upTo: 16 << 20)
            XCTAssertFalse(got6.isEmpty)

            for (options, id, what) in [
                (bySlug, photoID, "original through a link without downloads"),
                (byKey, otherID, "asset outside the link"),
            ] {
                do {
                    _ = try await anonymous.openOriginal(id: id, options: options)
                    XCTFail("\(what) succeeded")
                } catch ImmichError.unexpectedStatus(let status, _) {
                    XCTAssertEqual(status, 404, what)
                }
            }
            do {
                _ = try await anonymous.openOriginal(id: photoID)
                XCTFail("original without credentials succeeded")
            } catch ImmichError.unexpectedStatus(let status, _) {
                XCTAssertEqual(status, 401)
            }

            // Resumable downloads through the links: cut each one off partway, then resume it with a Range request,
            // still without credentials.
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shared-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let cases: [(Client.DownloadSource, Client.SharedLinkAccess, String)] = [
                (.original(), .key(keyLink.key), "original by link key"),
                (.videoPlayback, .slug(slug), "playback by link slug"),
            ]
            for (index, (source, link, what)) in cases.enumerated() {
                let cut = CutTransport(base: ImmichAPI.defaultTransport(), after: 1 << 20)
                let linkClient = Client(serverURL: url, transport: cut)
                let destination = directory.appendingPathComponent("shared-\(index).mp4")
                do {
                    try await linkClient.resumableDownload(id: videoID, to: destination, source: source, sharedLink: link)
                    XCTFail("\(what): cut-off download succeeded")
                } catch {}
                let have = try XCTUnwrap(
                    FileManager.default.attributesOfItem(atPath: destination.path + ".part")[.size] as? NSNumber, what
                ).int64Value
                XCTAssertEqual(have, 1 << 20, what)
                let total = try await linkClient.resumableDownload(
                    id: videoID, to: destination, source: source, sharedLink: link)
                XCTAssertEqual(total, Int64(video.count), what)
                XCTAssertEqual(try Data(contentsOf: destination), video, what)
                let last = await cut.last
                XCTAssertEqual(last?.range, "bytes=\(have)-", what)
                XCTAssertEqual(last?.status, 206, what)
            }
            do {
                try await anonymous.resumableDownload(
                    id: videoID, to: directory.appendingPathComponent("denied.mp4"), sharedLink: .slug(slug))
                XCTFail("resumable original through a link without downloads succeeded")
            } catch ImmichError.unexpectedStatus(let status, _) {
                XCTAssertEqual(status, 404)
            }
        } catch {
            failure = error
        }
        _ = try? await client.removeSharedLink(path: .init(id: keyLink.id))
        _ = try? await client.removeSharedLink(path: .init(id: slugLink.id))
        if let failure { throw failure }
    }

    func checkSync(_ client: Client, session: Client, photoID: String, videoID: String) async throws {
        let types: [Components.Schemas.SyncRequestType] = [.authUsersV1, .assetsV2]

        // The sync endpoints need the session; an API key gets a 403.
        do {
            for try await _ in client.syncStream(types) {}
            XCTFail("sync stream with an API key succeeded")
        } catch ImmichError.unexpectedStatus(let status, _) {
            XCTAssertEqual(status, 403)
        }

        func read(
            _ options: Client.SyncStreamOptions = .init()
        ) async throws -> (events: [SyncEvent], assets: [String: Components.Schemas.SyncAssetV2]) {
            var events: [SyncEvent] = []
            var assets: [String: Components.Schemas.SyncAssetV2] = [:]
            for try await event in session.syncStream(types, options: options) {
                events.append(event)
                if event.type == .assetV2 {
                    let asset = try event.decode(Components.Schemas.SyncAssetV2.self)
                    assets[asset.id] = asset
                }
            }
            return (events, assets)
        }

        // A new session gets everything, in the server's order, decoded into the generated types.
        let first = try await read()
        XCTAssertEqual(first.events.first?.type, .authUserV1)
        XCTAssertEqual(first.events.last?.type, .syncCompleteV1)
        let photo = try XCTUnwrap(first.assets[photoID], "photo not in the sync stream")
        XCTAssertEqual(photo.originalFileName, "integration.jpg")
        XCTAssertEqual(photo._type, .image)
        XCTAssertEqual(first.assets[videoID]?._type, .video)

        // The server keeps the acks as checkpoints.
        var acks = SyncAcks()
        for event in first.events { acks.add(event.ack) }
        let assetAck = try XCTUnwrap(first.events.last(where: { $0.type == .assetV2 })?.ack)
        try await session.ackSync(&acks)
        XCTAssertTrue(acks.isEmpty)
        let checkpoints = try await session.getSyncAck().ok.body.json
        XCTAssertEqual(checkpoints.first(where: { $0._type == .assetV2 })?.ack, assetAck)

        // After the ack, only assets changed since the checkpoint come again. Update IDs are UUIDv7, so they sort by
        // time.
        let second = try await read()
        XCTAssertEqual(second.events.last?.type, .syncCompleteV1)
        let checkpoint = try XCTUnwrap(assetAck.split(separator: "|").dropFirst().first)
        for event in second.events where event.type == .assetV2 {
            let updateID = try XCTUnwrap(event.ack.split(separator: "|").dropFirst().first)
            XCTAssertGreaterThan(updateID, checkpoint, "asset sent again from before the checkpoint")
        }

        // Reset starts over from the beginning.
        let reset = try await read(.init(reset: true))
        XCTAssertEqual(reset.events.last?.type, .syncCompleteV1)
        XCTAssertNotNil(reset.assets[photoID], "photo missing after reset")
        XCTAssertNotNil(reset.assets[videoID], "video missing after reset")
    }

    func checkThumbnailsAndPaging(_ client: Client, ids: [String]) async throws {
        // Thumbnails come from a background job that runs after metadata extraction, so waiting for them also means
        // the sort keys used by cursor paging have settled.
        for id in ids {
            var thumbnail: Data?
            var lastError: (any Error)?
            for _ in 0..<60 {
                do {
                    thumbnail = try await client.assetThumbnail(id: id)
                    break
                } catch {
                    lastError = error
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
            let thumb = try XCTUnwrap(
                thumbnail, "no thumbnail for \(id) after 2 minutes: \(String(describing: lastError))")
            XCTAssertFalse(thumb.isEmpty)
        }

        // Scope both searches to an album holding just these assets, so other assets on the server don't matter.
        let album = try await client.createAlbum(
            body: .json(.init(albumName: "paging", assetIds: ids))
        ).created.body.json

        var legacyIDs: [String] = []
        var legacyPages = 0
        for try await page in client.searchAssetPages(.init(albumIds: [album.id], size: 1)) {
            XCTAssertLessThanOrEqual(page.count, 1)
            legacyIDs += page.map(\.id)
            legacyPages += 1
            if legacyPages > 10 { break }
        }
        XCTAssertEqual(legacyIDs.sorted(), ids.sorted(), "page numbers")
        XCTAssertGreaterThanOrEqual(legacyPages, 3)

        var cursorQuery = Components.Schemas.MetadataSearchDto(size: 1)
        cursorQuery.filter = .init(albumIds: .init(any: [album.id]))
        cursorQuery.orderBy = .init(direction: .asc, field: .fileCreatedAt)
        var cursorIDs: [String] = []
        var cursorPages = 0
        for try await page in client.searchAssetPages(cursorQuery) {
            XCTAssertLessThanOrEqual(page.count, 1)
            cursorIDs += page.map(\.id)
            cursorPages += 1
            if cursorPages > 10 { break }
        }
        XCTAssertEqual(cursorIDs.sorted(), ids.sorted(), "cursor paging")
        XCTAssertGreaterThanOrEqual(cursorPages, 3)
    }
}

/// Cuts off the first 200 response body after `after` bytes, and records the range and status of the last request.
actor CutTransport: ClientTransport {
    let base: any ClientTransport
    let after: Int
    private var done = false
    private(set) var last: (range: String?, status: Int)?

    init(base: any ClientTransport, after: Int) {
        self.base = base
        self.after = after
    }

    func send(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let (response, responseBody) = try await base.send(
            request, body: body, baseURL: baseURL, operationID: operationID)
        last = (request.headerFields[.range], response.status.code)
        guard !done, response.status == .ok, let responseBody else { return (response, responseBody) }
        done = true
        let limit = after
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
                    continuation.finish(throwing: URLError(.networkConnectionLost))
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (response, HTTPBody(stream, length: responseBody.length, iterationBehavior: .single))
    }
}
