import Foundation
import HTTPTypes
import OpenAPIRuntime
import XCTest

@testable import Immich

final class ChecksumTests: XCTestCase {
    /// Same byte pattern as FileUploadTests.makeFile. Expected values from Python's hashlib.
    static func pattern(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
    }

    static let patternSHA1: [Int: String] = [
        55: "749bbefb28edc4638b28b2b9a9e03ab9a4032b90",
        56: "a5b6e9c29d201c774753ff8e7fb64931656f5e63",
        63: "d1a454409359fc372b4d22b3cea6488d6ba1be00",
        64: "39a0d8b645ad85f1f976731ed112ac9455e28b78",
        65: "d0c96e18890114a14716e9686528d2e3fdba8d9e",
        119: "562ecf8a430f8e1056e3619bae33628e9a1d0a4e",
        120: "353f6d2bf0e91aa91b74a2e0b3f297510f7d825f",
        128: "0060f2a7e34b6e4d459f560197ef93243732a400",
        1000: "414475341017ec91703435a6f290324818f983e9",
        700_000: "0e76dafffa7783b91a690f247e623019503e9e50",
    ]

    static func portable(_ data: Data) -> String {
        var sha = PortableSHA1()
        sha.update(data)
        return hexEncoded(sha.finalize())
    }

    func testPortableSHA1KnownVectors() {
        XCTAssertEqual(Self.portable(Data()), "da39a3ee5e6b4b0d3255bfef95601890afd80709")
        XCTAssertEqual(Self.portable(Data("abc".utf8)), "a9993e364706816aba3e25717850c26c9cd0d89d")
        XCTAssertEqual(
            Self.portable(Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)),
            "84983e441c3bd26ebaae4aa1f95129e5e54670f1")
        XCTAssertEqual(
            Self.portable(Data(repeating: 0x61, count: 1_000_000)), "34aa973cd4c4daa4f61eeb2bdbad27316534016f")
    }

    func testPortableSHA1PaddingBoundaries() {
        for (count, expected) in Self.patternSHA1 {
            XCTAssertEqual(Self.portable(Self.pattern(count)), expected, "length \(count)")
        }
    }

    func testPortableSHA1SplitUpdatesMatch() {
        let data = Self.pattern(1000)
        for split in [1, 7, 63, 64, 65, 333] {
            var sha = PortableSHA1()
            var start = 0
            while start < data.count {
                let end = min(start + split, data.count)
                sha.update(data[start..<end])
                start = end
            }
            XCTAssertEqual(hexEncoded(sha.finalize()), Self.patternSHA1[1000], "split \(split)")
        }
    }

    func testFinalizeDoesNotConsume() {
        var sha = PortableSHA1()
        sha.update(Data("ab".utf8))
        _ = sha.finalize()
        sha.update(Data("c".utf8))
        XCTAssertEqual(hexEncoded(sha.finalize()), "a9993e364706816aba3e25717850c26c9cd0d89d")
    }

    func testPublicDataChecksum() {
        XCTAssertEqual(ImmichAPI.sha1Checksum(of: Data("abc".utf8)), "a9993e364706816aba3e25717850c26c9cd0d89d")
        XCTAssertEqual(ImmichAPI.sha1Checksum(of: Self.pattern(65)), Self.patternSHA1[65])
    }

    func testFileChecksumMatchesData() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("immich-sha-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try Self.pattern(700_000).write(to: url)
        let checksum = try await ImmichAPI.sha1Checksum(of: url)
        XCTAssertEqual(checksum, Self.patternSHA1[700_000])

        // Small chunks, so the file is hashed across many reads.
        let chunked = try await ImmichAPI.sha1Checksum(for: UploadFile(url), chunkSize: 1000)
        XCTAssertEqual(chunked, Self.patternSHA1[700_000])
    }

    func testFileChecksumRejectsDirectory() async {
        do {
            _ = try await ImmichAPI.sha1Checksum(of: FileManager.default.temporaryDirectory)
            XCTFail("expected NotARegularFileError")
        } catch {
            XCTAssertTrue(error is NotARegularFileError, "\(error)")
        }
    }

    func temporaryFile(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("immich-sha-\(UUID().uuidString)")
        try data.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testEmptyFileChecksum() async throws {
        let url = try temporaryFile(Data())
        let checksum = try await ImmichAPI.sha1Checksum(of: url)
        XCTAssertEqual(checksum, "da39a3ee5e6b4b0d3255bfef95601890afd80709")
    }

    func testSymlinkChecksumFollowsLink() async throws {
        let target = try temporaryFile(Self.pattern(1000))
        let link = target.appendingPathExtension("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        addTeardownBlock { try? FileManager.default.removeItem(at: link) }
        let checksum = try await ImmichAPI.sha1Checksum(of: link)
        XCTAssertEqual(checksum, Self.patternSHA1[1000])
    }

    func testSizeChangeWhileHashingThrows() async throws {
        let url = try temporaryFile(Self.pattern(5000))
        let file = try UploadFile(url)
        try Self.pattern(4000).write(to: url)
        do {
            _ = try await ImmichAPI.sha1Checksum(for: file, chunkSize: 1000)
            XCTFail("expected FileChangedDuringUploadError")
        } catch is FileChangedDuringUploadError {}
    }

    // MARK: - File changed between checksum and upload

    func testUnchangedFilePassesCheck() throws {
        let url = try temporaryFile(Self.pattern(1000))
        XCTAssertNoThrow(try UploadFile(url).checkUnchanged())
    }

    func testSameSizeRewriteIsCaught() throws {
        let url = try temporaryFile(Self.pattern(1000))
        let file = try UploadFile(url)
        try Data(repeating: 0x41, count: 1000).write(to: url, options: [])
        try FileManager.default.setAttributes(
            [.modificationDate: file.modified.addingTimeInterval(5)], ofItemAtPath: url.path)
        XCTAssertThrowsError(try file.checkUnchanged()) { error in
            XCTAssertTrue(error is FileChangedDuringUploadError, "\(error)")
        }
    }

    func testReplacedByRenameIsCaught() throws {
        let url = try temporaryFile(Self.pattern(1000))
        let file = try UploadFile(url)
        guard file.fileNumber != nil else { throw XCTSkip("no inode numbers on this platform") }
        // Same size and modification date, new inode: like an editor saving through a temporary file.
        let other = try temporaryFile(Self.pattern(1000))
        try FileManager.default.setAttributes([.modificationDate: file.modified], ofItemAtPath: other.path)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: other, to: url)
        XCTAssertThrowsError(try file.checkUnchanged()) { error in
            XCTAssertTrue(error is FileChangedDuringUploadError, "\(error)")
        }
    }

    // MARK: - Upload header

    static let createdJSON = #"{"id":"0b0c7d3e-6d0e-4b8f-9c55-2f1a2b3c4d5e","status":"created"}"#

    static func client(_ transport: StubTransport) -> Client {
        Client(serverURL: URL(string: "https://photos.example.com")!, apiKey: "test-key", transport: transport)
    }

    static func checksumHeader(_ transport: StubTransport) async -> String? {
        await transport.requests.first?.request.headerFields[HTTPField.Name("x-immich-checksum")!]
    }

    func testFileUploadSendsChecksum() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("IMG_\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        try Self.pattern(1000).write(to: url)

        let transport = StubTransport(status: .created, json: Self.createdJSON)
        _ = try await Self.client(transport).uploadAsset(fileURL: url)
        let header = await Self.checksumHeader(transport)
        XCTAssertEqual(header, Self.patternSHA1[1000])
    }

    func testFileUploadCanSkipChecksum() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("IMG_\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        try Self.pattern(1000).write(to: url)

        let transport = StubTransport(status: .created, json: Self.createdJSON)
        _ = try await Self.client(transport).uploadAsset(fileURL: url, sendChecksum: false)
        let header = await Self.checksumHeader(transport)
        XCTAssertNil(header)
    }

    func testDataUploadSendsChecksumOnlyWhenGiven() async throws {
        let plain = StubTransport(status: .created, json: Self.createdJSON)
        _ = try await Self.client(plain).uploadAsset(data: Data("x".utf8), filename: "a.jpg", createdAt: Date())
        let none = await Self.checksumHeader(plain)
        XCTAssertNil(none)

        let given = StubTransport(status: .created, json: Self.createdJSON)
        let checksum = ImmichAPI.sha1Checksum(of: Data("x".utf8))
        _ = try await Self.client(given).uploadAsset(
            data: Data("x".utf8), filename: "a.jpg", createdAt: Date(), checksum: checksum)
        let sent = await Self.checksumHeader(given)
        XCTAssertEqual(sent, checksum)
    }
}
