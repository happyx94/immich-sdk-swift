import Foundation
import XCTest

@testable import Immich

final class FindFilesTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("immich-walk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root {
            // Undo a locked folder so it can be removed.
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: root.appendingPathComponent("locked").path)
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// Creates files (and their folders) under `dir`. A name ending in "/" makes an empty folder. Each file holds its
    /// own name.
    private func makeTree(_ names: [String], in dir: URL? = nil) throws {
        let base = dir ?? root!
        for name in names {
            let url = base.appendingPathComponent(name)
            if name.hasSuffix("/") {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                continue
            }
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(name.utf8).write(to: url)
        }
    }

    private func rel(_ urls: [URL], from base: URL? = nil) -> [String] {
        let prefix = (base ?? root!).path + "/"
        return urls.map { url in
            let p = url.path
            return p.hasPrefix(prefix) ? String(p.dropFirst(prefix.count)) : p
        }
    }

    private static let tree = [
        "a.jpg", "b.JPG", "c.txt", "d.mp4", "noext", ".hidden.jpg", "e.xmp", "x.heic",
        "2024/01/p.jpg", "2024/01/q.png", "2024/02/r.jpg", "2024/notes.md",
        ".thumbs/t.jpg", "node_modules/m.jpg", "a/b.jpg", "a.b/c.jpg", "empty/",
    ]

    func testOptions() throws {
        try makeTree(Self.tree)
        typealias W = ImmichAPI.WalkOptions
        let cases: [(String, W, [String])] = [
            ("defaults", W(), ["a.jpg", "b.JPG", "d.mp4", "x.heic"]),
            (
                "recursive", W(recursive: true),
                [
                    "2024/01/p.jpg", "2024/01/q.png", "2024/02/r.jpg", "a.b/c.jpg", "a.jpg", "a/b.jpg", "b.JPG",
                    "d.mp4", "node_modules/m.jpg", "x.heic",
                ]
            ),
            (
                "hidden", W(recursive: true, include: ["*.jpg"], includeHidden: true),
                [
                    ".hidden.jpg", ".thumbs/t.jpg", "2024/01/p.jpg", "2024/02/r.jpg", "a.b/c.jpg", "a.jpg",
                    "a/b.jpg", "node_modules/m.jpg",
                ]
            ),
            (
                "exclude prunes folder", W(recursive: true, exclude: ["node_modules", "2024"]),
                ["a.b/c.jpg", "a.jpg", "a/b.jpg", "b.JPG", "d.mp4", "x.heic"]
            ),
            ("include path", W(recursive: true, include: ["2024/*/*.jpg"]), ["2024/01/p.jpg", "2024/02/r.jpg"]),
            ("double star", W(recursive: true, include: ["**/01/**"]), ["2024/01/p.jpg", "2024/01/q.png"]),
            ("double star zero dirs", W(recursive: true, include: ["**/a.jpg"]), ["a.jpg"]),
            ("glob is case sensitive", W(include: ["*.jpg"]), ["a.jpg"]),
            ("class", W(include: ["[a-c].*"]), ["a.jpg", "b.JPG"]),
            ("negated class", W(include: ["[!a]*"]), ["b.JPG", "d.mp4", "x.heic"]),
            (
                "question mark", W(recursive: true, include: ["?.jpg"]),
                ["2024/01/p.jpg", "2024/02/r.jpg", "a.b/c.jpg", "a.jpg", "a/b.jpg", "node_modules/m.jpg"]
            ),
            ("star does not cross slash", W(recursive: true, include: ["2024/*.jpg"]), []),
            ("exclude file", W(exclude: ["*.mp4", "/a.jpg"]), ["b.JPG", "x.heic"]),
            ("extensions", W(recursive: true, extensions: [".TXT", "md"]), ["2024/notes.md", "c.txt"]),
            (
                "exclude path prunes folder", W(recursive: true, exclude: ["2024/01"]),
                [
                    "2024/02/r.jpg", "a.b/c.jpg", "a.jpg", "a/b.jpg", "b.JPG", "d.mp4", "node_modules/m.jpg",
                    "x.heic",
                ]
            ),
            (
                "exclude double star prunes folder", W(recursive: true, exclude: ["2024/**", "node_modules/"]),
                ["a.b/c.jpg", "a.jpg", "a/b.jpg", "b.JPG", "d.mp4", "x.heic"]
            ),
            ("empty extension entries dropped", W(extensions: ["", ".", "txt"]), ["c.txt"]),
            (
                "any extension", W(extensions: ["jpg"], anyExtension: true),
                ["a.jpg", "b.JPG", "c.txt", "d.mp4", "e.xmp", "noext", "x.heic"]
            ),
        ]
        for (name, options, want) in cases {
            let got = try ImmichAPI.findFiles(in: root, options: options)
            XCTAssertEqual(rel(got), want, name)
        }
    }

    func testOrderIsByRelativePathBytes() throws {
        // "." (0x2E) sorts before "/" (0x2F), so a.jpg comes before a/x.jpg.
        try makeTree(["a/x.jpg", "a.jpg", "a-b.jpg", "B.jpg"])
        let got = try ImmichAPI.findFiles(in: root, options: .init(recursive: true))
        XCTAssertEqual(rel(got), ["B.jpg", "a-b.jpg", "a.jpg", "a/x.jpg"])
    }

    func testSkipsSymlinks() throws {
        try makeTree(["real.jpg", "dir/in.jpg", "other/outside.jpg"])
        let fm = FileManager.default
        try fm.createSymbolicLink(
            at: root.appendingPathComponent("link.jpg"), withDestinationURL: root.appendingPathComponent("real.jpg"))
        try fm.createSymbolicLink(
            at: root.appendingPathComponent("linkdir"), withDestinationURL: root.appendingPathComponent("other"))
        let got = try ImmichAPI.findFiles(in: root, options: .init(recursive: true, exclude: ["other"]))
        XCTAssertEqual(rel(got), ["dir/in.jpg", "real.jpg"])

        // The directory itself may be a link, also when walking into subfolders.
        try makeTree(["other/sub/deep.jpg"])
        let link = root.appendingPathComponent("rootlink")
        try fm.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("other"))
        let viaLink = try ImmichAPI.findFiles(in: link, options: .init(recursive: true))
        XCTAssertEqual(rel(viaLink, from: link), ["outside.jpg", "sub/deep.jpg"])
    }

    func testUnicodeNames() throws {
        // A combining mark (U+0301) right after "/" or a leading "." must not change where names split or what
        // counts as hidden. Order is by UTF-8 bytes, and only A-Z are folded in extensions.
        // Names are picked to list the same on case-insensitive and normalizing file systems (macOS): no two differ
        // only by case, and U+00F8 has no decomposed form.
        try makeTree(["a/\u{301}b.jpg", ".\u{301}x.jpg", "\u{f8}.jpg", "z.jpg", "Y.jpg", "f.I", "f.\u{130}"])
        let all = try ImmichAPI.findFiles(in: root, options: .init(recursive: true))
        XCTAssertEqual(
            rel(all).map { Array($0.unicodeScalars) },
            ["Y.jpg", "a/\u{301}b.jpg", "z.jpg", "\u{f8}.jpg"].map { Array($0.unicodeScalars) })
        let underA = try ImmichAPI.findFiles(in: root, options: .init(recursive: true, include: ["a/*"]))
        XCTAssertEqual(rel(underA).map { Array($0.unicodeScalars) }, [Array("a/\u{301}b.jpg".unicodeScalars)])
        let i = try ImmichAPI.findFiles(in: root, options: .init(extensions: ["i"]))
        XCTAssertEqual(rel(i), ["f.I"])
    }

    func testErrors() throws {
        try makeTree(["a.jpg"])
        for bad in ["[abc", "a/[", "", "/", "a//b", "[]", "[!]"] {
            XCTAssertThrowsError(try ImmichAPI.findFiles(in: root, options: .init(exclude: [bad])), bad) { error in
                XCTAssertEqual(error as? ImmichAPI.PatternError, ImmichAPI.PatternError(pattern: bad))
            }
        }
        XCTAssertThrowsError(try ImmichAPI.findFiles(in: root.appendingPathComponent("nope"))) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileReadNoSuchFile)
        }
        let file = root.appendingPathComponent("a.jpg")
        XCTAssertThrowsError(try ImmichAPI.findFiles(in: file)) { error in
            XCTAssertEqual(error as? ImmichAPI.NotADirectoryError, ImmichAPI.NotADirectoryError(url: file))
        }
    }

    func testUnreadableFolderStopsTheWalk() throws {
        #if os(Linux) || os(macOS)
            guard getuid() != 0 else { throw XCTSkip("needs a non-root user") }
            try makeTree(["a.jpg", "locked/b.jpg"])
            let locked = root.appendingPathComponent("locked")
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
            XCTAssertThrowsError(try ImmichAPI.findFiles(in: root, options: .init(recursive: true)))
            // Not recursive: the folder is never opened.
            XCTAssertEqual(rel(try ImmichAPI.findFiles(in: root)), ["a.jpg"])
        #else
            throw XCTSkip("POSIX permissions only checked on Linux and macOS")
        #endif
    }

    func testSegmentMatch() {
        let cases: [(String, String, Bool)] = [
            ("*", "", true), ("*", "abc", true), ("a*c", "abbbc", true), ("a*c", "abcd", false),
            ("*.*", "a.b.c", true), ("a**b", "axxb", true), ("?", "", false), ("[]]", "]", true),
            ("[!]]", "a", true), ("[!]]", "]", false), ("[a-]", "-", true), ("[a-c]x", "bx", true),
            ("[a-c]x", "dx", false), ("é*", "été", true), ("?", "é", true),
        ]
        for (pattern, name, want) in cases {
            XCTAssertEqual(
                WalkPattern.segmentMatch(Array(pattern.unicodeScalars), Array(name.unicodeScalars)), want,
                "\(pattern) vs \(name)")
        }
    }

    func testDefaultExtensions() {
        for e in ["jpg", "heic", "dng", "mp4", "mov"] {
            XCTAssertTrue(ImmichAPI.defaultMediaExtensions.contains(e), e)
        }
        XCTAssertFalse(ImmichAPI.defaultMediaExtensions.contains("xmp"))
        XCTAssertEqual(ImmichAPI.fileExtension(Array("a.B.JPG".unicodeScalars)), Array("jpg".utf8))
        XCTAssertEqual(ImmichAPI.fileExtension(Array(".jpg".unicodeScalars)), [])
        XCTAssertEqual(ImmichAPI.fileExtension(Array("noext".unicodeScalars)), [])
    }

    func testUploadDirectory() async throws {
        try makeTree(["x.jpg", "sub/y.jpg", "sub/skip.txt", ".z.jpg"])
        let transport = LibraryTransport()
        let known = ImmichAPI.sha1Checksum(of: Data("x.jpg".utf8))
        await transport.set { $0.known[known] = "00000000-0000-4000-8000-0000000000aa" }
        let client = Client(
            serverURL: URL(string: "https://photos.example.com")!, apiKey: "test-key", transport: transport)

        // A dry run first: same files, same checks, nothing sent.
        let preview = try await client.dryRunUploadDirectory(at: root, options: .init(recursive: true))
        XCTAssertEqual(rel(preview.map(\.fileURL)), ["sub/y.jpg", "x.jpg"])
        guard case .wouldUpload = preview[0].outcome,
            case .alreadyOnServer("00000000-0000-4000-8000-0000000000aa", false) = preview[1].outcome
        else {
            return XCTFail("dry run outcomes: \(preview.map(\.outcome))")
        }
        let previewUploads = await transport.uploads.count
        XCTAssertEqual(previewUploads, 0)
        do {
            _ = try await client.dryRunUploadDirectory(at: root, options: .init(include: ["["]))
            XCTFail("no error for a bad pattern in a dry run")
        } catch is ImmichAPI.PatternError {}

        let results = try await client.uploadDirectory(at: root, options: .init(recursive: true))
        XCTAssertEqual(rel(results.map(\.fileURL)), ["sub/y.jpg", "x.jpg"])
        guard case .uploaded = results[0].outcome,
            case .alreadyOnServer("00000000-0000-4000-8000-0000000000aa", false) = results[1].outcome
        else {
            return XCTFail("outcomes: \(results.map(\.outcome))")
        }
        let uploads = await transport.uploads.count
        XCTAssertEqual(uploads, 1)

        // A walk error sends nothing.
        let checksBefore = await transport.checks.count
        do {
            _ = try await client.uploadDirectory(at: root, options: .init(include: ["["]))
            XCTFail("no error for a bad pattern")
        } catch is ImmichAPI.PatternError {}
        let checksAfter = await transport.checks.count
        XCTAssertEqual(checksAfter, checksBefore)

        // A task cancelled by the time the walk ends sends nothing.
        let dir: URL = root
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.uploadDirectory(at: dir)
        }
        do {
            _ = try await cancelled.value
            XCTFail("no error after cancel")
        } catch is CancellationError {}
        let checksAfterCancel = await transport.checks.count
        XCTAssertEqual(checksAfterCancel, checksBefore)

        // An empty folder makes no requests.
        try makeTree(["empty/"])
        let none = try await client.uploadDirectory(at: root.appendingPathComponent("empty"))
        XCTAssertTrue(none.isEmpty)
        let checksEnd = await transport.checks.count
        XCTAssertEqual(checksEnd, checksBefore)
    }
}
