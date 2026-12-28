import Foundation
import OpenAPIRuntime
import XCTest

@testable import Immich

/// Collects progress calls from a `@Sendable` callback.
final class DownloadCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [Client.DownloadProgress] = []

    func record(_ progress: Client.DownloadProgress) {
        lock.lock()
        calls.append(progress)
        lock.unlock()
    }

    var all: [Client.DownloadProgress] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }
}

extension DownloadTests {
    /// Checks that values only go up, are at least a step apart except the last, and the last covers `count`.
    func checkDownloadProgress(
        _ calls: [Client.DownloadProgress], count: Int64, total: Int64?, file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let lastCall = calls.last else { return XCTFail("no progress calls", file: file, line: line) }
        let step = Swift.max((total ?? 0) / 100, ProgressThrottle.minimumStep)
        var previous: Int64 = 0
        for (i, call) in calls.enumerated() {
            XCTAssertEqual(call.totalBytes, total, "call \(i)", file: file, line: line)
            if i > 0 { XCTAssertGreaterThan(call.bytesReceived, previous, "call \(i)", file: file, line: line) }
            if i < calls.count - 1 {
                XCTAssertGreaterThanOrEqual(call.bytesReceived - previous, step, "call \(i)", file: file, line: line)
            }
            previous = call.bytesReceived
        }
        XCTAssertEqual(lastCall.bytesReceived, count, file: file, line: line)
    }

    func testDownloadProgressToFile() async throws {
        let chunks: [ArraySlice<UInt8>] = (0..<40).map { i in ArraySlice(repeating: UInt8(i), count: 100_000) }
        let body = chunkedBody(chunks, length: .known(4_000_000))
        let transport = ScriptedTransport([.init(contentType: "video/mp4", body: body)])
        let destination = directory.appendingPathComponent("clip.mp4")
        let calls = DownloadCalls()

        let written = try await client(transport).downloadAsset(id: "a1", to: destination) { calls.record($0) }
        XCTAssertEqual(written, 4_000_000)
        XCTAssertEqual(try Data(contentsOf: destination), Data(chunks.joined()))
        XCTAssertEqual(try leftovers(), [])
        checkDownloadProgress(calls.all, count: 4_000_000, total: 4_000_000)
        XCTAssertEqual(calls.all.last?.fractionCompleted, 1)
        let path = await transport.requests.first?.request.path
        XCTAssertEqual(path, "/assets/a1/original")
    }

    func testDownloadProgressUnknownLength() async throws {
        let chunks: [ArraySlice<UInt8>] = (0..<10).map { _ in ArraySlice(repeating: 1, count: 100_000) }
        let transport = ScriptedTransport([.init(contentType: "video/mp4", body: chunkedBody(chunks, length: .unknown))])
        let calls = DownloadCalls()
        try await client(transport).downloadAsset(id: "a1", to: directory.appendingPathComponent("clip.mp4")) {
            calls.record($0)
        }
        checkDownloadProgress(calls.all, count: 1_000_000, total: nil)
        XCTAssertNil(calls.all.last?.fractionCompleted)
    }

    func testDownloadProgressLongerThanAnnounced() async throws {
        // A proxy that compresses the response makes the announced length too small; the total is dropped then.
        let body = chunkedBody([ArraySlice<UInt8>(repeating: 2, count: 30)], length: .known(12))
        let transport = ScriptedTransport([.init(contentType: "image/jpeg", body: body)])
        let calls = DownloadCalls()
        let written = try await client(transport).downloadAsset(id: "a1", to: directory.appendingPathComponent("p.jpg")) {
            calls.record($0)
        }
        XCTAssertEqual(written, 30)
        XCTAssertEqual(calls.all, [.init(bytesReceived: 30, totalBytes: nil)])
    }

    func testDownloadProgressShortBodyHasNoFinalCall() async throws {
        let body = chunkedBody([ArraySlice<UInt8>(repeating: 1, count: 10)], length: .known(20))
        let transport = ScriptedTransport([.init(contentType: "image/jpeg", body: body)])
        let calls = DownloadCalls()
        do {
            try await client(transport).downloadAsset(id: "a1", to: directory.appendingPathComponent("p.jpg")) {
                calls.record($0)
            }
            XCTFail("expected IncompleteDownloadError")
        } catch is IncompleteDownloadError {}
        XCTAssertEqual(calls.all, [])
    }

    func testDownloadProgressEmptyBody() async throws {
        let transport = ScriptedTransport([.init(contentType: "image/jpeg", body: chunkedBody([], length: .known(0)))])
        let calls = DownloadCalls()
        let written = try await client(transport).downloadAsset(id: "a1", to: directory.appendingPathComponent("e")) {
            calls.record($0)
        }
        XCTAssertEqual(written, 0)
        XCTAssertEqual(calls.all, [.init(bytesReceived: 0, totalBytes: 0)])
        XCTAssertEqual(calls.all.first?.fractionCompleted, 1)
    }

    func testDownloadProgressStatusErrorHasNoCalls() async throws {
        let transport = ScriptedTransport([.init(status: .notFound, body: HTTPBody(#"{"message":"Not found"}"#))])
        let calls = DownloadCalls()
        do {
            try await client(transport).downloadAsset(id: "a1", to: directory.appendingPathComponent("p.jpg")) {
                calls.record($0)
            }
            XCTFail("expected unexpectedStatus")
        } catch let error as ImmichError {
            XCTAssertEqual(error, .unexpectedStatus(404, operation: "downloadAsset"))
        }
        XCTAssertEqual(calls.all, [])
    }

    func testThumbnailProgress() async throws {
        let chunks: [ArraySlice<UInt8>] = (0..<7).map { _ in ArraySlice(repeating: 3, count: 100_000) }
        let transport = ScriptedTransport([
            .init(contentType: "image/webp", body: chunkedBody(chunks, length: .known(700_000)))
        ])
        let calls = DownloadCalls()
        let data = try await client(transport).assetThumbnail(id: "a1", size: .preview) { calls.record($0) }
        XCTAssertEqual(data.count, 700_000)
        checkDownloadProgress(calls.all, count: 700_000, total: 700_000)
        let path = await transport.requests.first?.request.path
        XCTAssertEqual(path, "/assets/a1/thumbnail?size=preview")
    }

    func testThumbnailProgressTooLargeHasNoFinalCall() async throws {
        let chunks: [ArraySlice<UInt8>] = (0..<4).map { _ in ArraySlice(repeating: 3, count: 100) }
        let transport = ScriptedTransport([.init(contentType: "image/jpeg", body: chunkedBody(chunks, length: .unknown))])
        let calls = DownloadCalls()
        do {
            _ = try await client(transport).assetThumbnail(id: "a1", maxBytes: 250) { calls.record($0) }
            XCTFail("expected a too-many-bytes error")
        } catch {
            XCTAssertTrue(String(describing: error).contains("maximum allowed 250 bytes"), "\(error)")
        }
        XCTAssertEqual(calls.all, [])
    }

    func testThumbnailProgressShortBodyHasNoFinalCall() async throws {
        let body = chunkedBody([ArraySlice<UInt8>(repeating: 1, count: 10)], length: .known(20))
        let transport = ScriptedTransport([.init(contentType: "image/jpeg", body: body)])
        let calls = DownloadCalls()
        let data = try await client(transport).assetThumbnail(id: "a1") { calls.record($0) }
        XCTAssertEqual(data.count, 10)
        XCTAssertEqual(calls.all, [])
    }

    func testDownloadProgressWithEditedAndOneBigChunk() async throws {
        let body = chunkedBody([ArraySlice<UInt8>(repeating: 6, count: 2 << 20)], length: .known(2 << 20))
        let transport = ScriptedTransport([.init(contentType: "video/mp4", body: body)])
        let calls = DownloadCalls()
        try await client(transport).downloadAsset(id: "a1", to: directory.appendingPathComponent("c"), edited: true) {
            calls.record($0)
        }
        XCTAssertEqual(calls.all, [.init(bytesReceived: 2 << 20, totalBytes: 2 << 20)])
        let path = await transport.requests.first?.request.path
        XCTAssertEqual(path, "/assets/a1/original?edited=true")
    }

    func testDownloadCounterDropsTotalWhenExceeded() {
        let calls = DownloadCalls()
        let counter = DownloadCounter(length: .known(1 << 20)) { calls.record($0) }
        counter.add(512 << 10)
        counter.add(768 << 10)
        counter.finish()
        XCTAssertEqual(
            calls.all,
            [.init(bytesReceived: 512 << 10, totalBytes: 1 << 20), .init(bytesReceived: 1280 << 10, totalBytes: nil)])
        XCTAssertEqual(calls.all.first?.fractionCompleted, 0.5)
        XCTAssertNil(calls.all.last?.fractionCompleted)
    }

    func testDownloadCounterThrottle() {
        let calls = DownloadCalls()
        let counter = DownloadCounter(length: .known(100 << 20)) { calls.record($0) }
        // 1% of 100 MiB is 1 MiB, so 64 KiB chunks report every 16 chunks.
        for _ in 0..<1600 { counter.add(64 << 10) }
        counter.finish()
        counter.finish()
        checkDownloadProgress(calls.all, count: 100 << 20, total: 100 << 20)
        XCTAssertEqual(calls.all.count, 100)
    }
}
