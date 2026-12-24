import Foundation
import OpenAPIRuntime
import XCTest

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

        let ping = try await Client(serverURL: url, apiKey: "").pingServer().ok.body.json
        XCTAssertEqual(ping.res, "pong")

        // The public endpoints ignore the empty key.
        let anonymous = Client(serverURL: url, apiKey: "")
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
        print("server v\(version.major).\(version.minor).\(version.patch), client generated from \(Immich.version)")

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

        let info = try await client.getAssetInfo(path: .init(id: up.id)).ok.body.json
        XCTAssertEqual(info.originalFileName, "integration.jpg")
        XCTAssertEqual(info._type, .image)

        let album = try await client.createAlbum(
            body: .json(.init(albumName: "integration", assetIds: [up.id]))
        ).created.body.json
        let albums = try await client.getAllAlbums().ok.body.json
        XCTAssertTrue(albums.contains { $0.id == album.id && $0.assetCount == 1 }, "album not listed with 1 asset")

        let original = try await client.downloadAsset(path: .init(id: up.id)).ok.body.binary
        let downloaded = try await Data(collecting: original, upTo: 10 << 20)
        XCTAssertEqual(downloaded, data)

        let deleted = try await client.deleteAssets(body: .json(.init(force: true, ids: [up.id])))
        guard case .noContent = deleted else { return XCTFail("delete: \(deleted)") }
    }
}
