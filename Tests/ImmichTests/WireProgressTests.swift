import Foundation
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import Immich

final class ProgressGateTests: XCTestCase {
    private let mib: Int64 = 1 << 20

    func testReadsUntilWireTakesOver() {
        let calls = ProgressCalls()
        let total = 10 * mib
        let gate = ProgressGate(total: total, checksum: nil, handler: { calls.add($0) })
        gate.reportRead(.init(bytesSent: 300_000, totalBytes: total))
        gate.link()
        gate.reportRead(.init(bytesSent: 600_000, totalBytes: total))  // reads count until the first wire report
        XCTAssertFalse(gate.usesWire)
        gate.reportWire(200_000)  // behind what was already reported, but wire takes over
        XCTAssertTrue(gate.usesWire)
        gate.reportRead(.init(bytesSent: 1_500_000, totalBytes: total))  // reads no longer count
        gate.reportWire(800_000)  // less than a step on
        gate.reportWire(900_000)
        gate.reportWire(total + 400)  // framing: held below the file size
        gate.finish()
        gate.finish()
        XCTAssertEqual(calls.all.map(\.bytesSent), [300_000, 600_000, 900_000, total - 1, total])
    }

    func testWireIsIgnoredUntilLinked() {
        let calls = ProgressCalls()
        let gate = ProgressGate(total: 10 * mib, checksum: nil, handler: { calls.add($0) })
        gate.reportWire(5 * mib)
        XCTAssertEqual(calls.all, [])
        XCTAssertFalse(gate.usesWire)
    }

    func testFinishDoesNotRepeatTheEnd() {
        let calls = ProgressCalls()
        let gate = ProgressGate(total: 1000, checksum: nil, handler: { calls.add($0) })
        gate.reportRead(.init(bytesSent: 1000, totalBytes: 1000))
        gate.finish()
        XCTAssertEqual(calls.all, [.init(bytesSent: 1000, totalBytes: 1000)])
    }

    func testReadsOnlyGoUp() {
        let calls = ProgressCalls()
        let gate = ProgressGate(total: 2 * mib, checksum: nil, handler: { calls.add($0) })
        gate.reportRead(.init(bytesSent: mib, totalBytes: 2 * mib))
        gate.reportRead(.init(bytesSent: 300_000, totalBytes: 2 * mib))  // the body read again from the start
        gate.reportRead(.init(bytesSent: 2 * mib, totalBytes: 2 * mib))
        XCTAssertEqual(calls.all.map(\.bytesSent), [mib, 2 * mib])
    }

    func testEmptyFileOverTheWire() {
        let calls = ProgressCalls()
        let gate = ProgressGate(total: 0, checksum: nil, handler: { calls.add($0) })
        gate.link()
        gate.reportWire(180)
        gate.finish()
        gate.finish()
        XCTAssertEqual(calls.all, [.init(bytesSent: 0, totalBytes: 0)])
    }

    func testNothingAfterClose() {
        let calls = ProgressCalls()
        let gate = ProgressGate(total: 10 * mib, checksum: nil, handler: { calls.add($0) })
        gate.close()
        gate.reportRead(.init(bytesSent: mib, totalBytes: 10 * mib))
        gate.link()
        gate.reportWire(2 * mib)
        gate.finish()
        XCTAssertEqual(calls.all, [])
    }
}

#if canImport(Darwin)
    final class WireProgressRegistryTests: XCTestCase {
        private let session = URLSession(configuration: .ephemeral)

        private func task(_ method: String, _ path: String, checksum: String?) -> URLSessionTask {
            var request = URLRequest(url: URL(string: "https://photos.example.com/api\(path)")!)
            request.httpMethod = method
            request.setValue(checksum, forHTTPHeaderField: "x-immich-checksum")
            return session.uploadTask(withStreamedRequest: request)
        }

        private func gate(_ checksum: String?, _ calls: ProgressCalls = ProgressCalls()) -> ProgressGate {
            ProgressGate(total: 10 << 20, checksum: checksum, handler: { calls.add($0) })
        }

        func testLinksByChecksum() {
            let registry = WireProgressRegistry()
            let calls = ProgressCalls()
            let a = gate("aaa", calls)
            let b = gate("bbb")
            registry.register(a)
            registry.register(b)
            let task = task("POST", "/assets", checksum: "aaa")
            defer { task.cancel() }
            registry.taskCreated(task)
            XCTAssertTrue(a.isLinked)
            XCTAssertFalse(b.isLinked)
            XCTAssertEqual(registry.linkCount, 1)
            registry.bytesSent(task, total: 1 << 20)
            XCTAssertEqual(calls.all.map(\.bytesSent), [1 << 20])

            // Once the upload ends, the task's reports go nowhere.
            registry.unregister(a)
            registry.bytesSent(task, total: 5 << 20)
            XCTAssertEqual(calls.all.map(\.bytesSent), [1 << 20])
        }

        func testUploadsThatCantBeToldApartAreLeftAlone() {
            let registry = WireProgressRegistry()
            let same = [gate("ccc"), gate("ccc")]
            let none = gate(nil)
            (same + [none]).forEach(registry.register)
            let tasks = [task("POST", "/assets", checksum: "ccc"), task("POST", "/assets", checksum: nil)]
            defer { tasks.forEach { $0.cancel() } }
            tasks.forEach(registry.taskCreated)
            XCTAssertFalse(same[0].isLinked)
            XCTAssertFalse(same[1].isLinked)
            XCTAssertFalse(none.isLinked, "no checksum, so it could be any upload")
            XCTAssertEqual(registry.linkCount, 0)
        }

        func testOtherRequestsAndFinishedUploadsAreIgnored() {
            let registry = WireProgressRegistry()
            let a = gate("ddd")
            registry.register(a)
            let tasks = [task("GET", "/assets", checksum: "ddd"), task("POST", "/albums", checksum: "ddd")]
            defer { tasks.forEach { $0.cancel() } }
            tasks.forEach(registry.taskCreated)
            XCTAssertFalse(a.isLinked)

            registry.unregister(a)
            let late = task("POST", "/assets", checksum: "ddd")
            defer { late.cancel() }
            registry.taskCreated(late)
            XCTAssertFalse(a.isLinked)
            XCTAssertEqual(registry.linkCount, 0)
        }
    }
#endif

/// Uploads through the default transport to scripts/redirect_test_server.py, which reads the whole body. Skipped
/// unless REDIRECT_TEST_SERVER is set, like RedirectTests.
final class RealUploadProgressTests: XCTestCase {
    func testProgressOverTheDefaultTransport() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let value = env["REDIRECT_TEST_SERVER"], let server = URL(string: value) else {
            if env["REDIRECT_TEST_REQUIRED"] == "1" { XCTFail("REDIRECT_TEST_SERVER must be set in CI") }
            throw XCTSkip("REDIRECT_TEST_SERVER not set")
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("immich-wire-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let size = 6 << 20 + 4321
        let url = directory.appendingPathComponent("big.mov")
        try Data(repeating: 3, count: size).write(to: url)

        #if canImport(Darwin)
            let linkedBefore = WireProgressRegistry.shared.linkCount
        #endif
        let calls = ProgressCalls()
        let client = Client(serverURL: server, apiKey: "k")
        let result = try await client.uploadAsset(fileURL: url, progress: { calls.add($0) })
        XCTAssertEqual(result.id, "00000000-0000-4000-8000-000000000001")
        XCTAssertFalse(result.isDuplicate)

        let all = calls.all
        XCTAssertEqual(all.last, .init(bytesSent: Int64(size), totalBytes: Int64(size)))
        XCTAssertGreaterThan(all.count, 2)
        XCTAssertLessThan(all[all.count - 2].bytesSent, Int64(size))
        for (previous, next) in zip(all, all.dropFirst()) {
            XCTAssertGreaterThan(next.bytesSent, previous.bytesSent)
        }
        #if canImport(Darwin)
            XCTAssertEqual(WireProgressRegistry.shared.linkCount, linkedBefore + 1, "progress didn't follow the network")
        #endif
    }
}
