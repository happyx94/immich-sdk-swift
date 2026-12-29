import Foundation
import HTTPTypes
import OpenAPIRuntime
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import Immich

/// Shared-link keys and slugs travel in the query and a password may sit in the server URL. None of them may show up
/// in a thrown error's text.
final class RedactionTests: XCTestCase {
    private let key = "linkkey-s3cr3t-0001"
    private let slug = "slug-s3cr3t-0002"
    private let password = "hunter2-pw"
    private var serverURL: URL { URL(string: "https://viewer:\(password)@photos.example.com/immich")! }

    /// A URLError the way URLSession builds one: the failing URL in the user info, often in the message too.
    private static func urlError(_ url: URL) -> URLError {
        URLError(
            .cannotConnectToHost,
            userInfo: [
                NSURLErrorFailingURLErrorKey: url,
                NSURLErrorFailingURLStringErrorKey: url.absoluteString,
                NSLocalizedDescriptionKey: "Could not connect to \(url.absoluteString)",
                NSUnderlyingErrorKey: NSError(
                    domain: "kCFErrorDomainCFNetwork", code: -1004,
                    userInfo: [NSURLErrorFailingURLStringErrorKey: url.absoluteString]),
            ])
    }

    private struct FailingTransport: ClientTransport {
        func send(
            _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
        ) async throws -> (HTTPResponse, HTTPBody?) {
            throw RedactionTests.urlError(URL(string: baseURL.absoluteString + (request.path ?? ""))!)
        }
    }

    /// Answers 200 with a body that sends one chunk and then fails like a dropped connection.
    private struct DroppingTransport: ClientTransport {
        func send(
            _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
        ) async throws -> (HTTPResponse, HTTPBody?) {
            let url = URL(string: baseURL.absoluteString + (request.path ?? ""))!
            var response = HTTPResponse(status: .ok)
            response.headerFields[.contentType] = "application/octet-stream"
            response.headerFields[.eTag] = "\"e1\""
            response.headerFields[.contentLength] = "8"
            return (response, HTTPBody(Dropping(url: url), length: .known(8), iterationBehavior: .single))
        }
    }

    private struct Dropping: AsyncSequence, Sendable {
        typealias Element = HTTPBody.ByteChunk
        let url: URL
        struct AsyncIterator: AsyncIteratorProtocol {
            let url: URL
            var sent = false
            mutating func next() async throws -> HTTPBody.ByteChunk? {
                if sent { throw RedactionTests.urlError(url) }
                sent = true
                return [1, 2, 3, 4]
            }
        }
        func makeAsyncIterator() -> AsyncIterator { AsyncIterator(url: url) }
    }

    private func assertClean(_ error: any Error, file: StaticString = #filePath, line: UInt = #line) {
        var texts = [String(describing: error), String(reflecting: error), error.localizedDescription]
        if let e = error as? ClientError {
            texts.append(String(describing: e.underlyingError))
            texts.append(String(describing: e.operationInput))
            texts.append(e.request?.path ?? "")
            texts.append(e.baseURL?.absoluteString ?? "")
            if let u = e.underlyingError as? URLError {
                texts.append(u.failingURL?.absoluteString ?? "")
                texts.append(String(describing: u.userInfo))
            }
        }
        if let u = error as? URLError {
            texts.append(u.failingURL?.absoluteString ?? "")
            texts.append(String(describing: u.userInfo))
        }
        for text in texts {
            for secret in [key, slug, password] {
                XCTAssertFalse(text.contains(secret), "\(secret) leaked: \(text)", file: file, line: line)
            }
        }
    }

    func testOpenOriginalTransportErrorHidesKeyAndPassword() async throws {
        let client = Client(serverURL: serverURL, apiKey: "api-key", transport: FailingTransport())
        do {
            _ = try await client.openOriginal(id: "a1", options: .init(sharedLinkKey: key))
            XCTFail("expected an error")
        } catch {
            assertClean(error)
            // Still the runtime's error type, with the same URLError code and the query shape kept.
            let clientError = try XCTUnwrap(error as? ClientError)
            let urlError = try XCTUnwrap(clientError.underlyingError as? URLError)
            XCTAssertEqual(urlError.code, .cannotConnectToHost)
            XCTAssertEqual(
                urlError.failingURL?.absoluteString,
                "https://viewer:REDACTED@photos.example.com/immich/api/assets/a1/original?key=REDACTED")
            XCTAssertEqual(clientError.request?.path, "/assets/a1/original?key=REDACTED")
            XCTAssertEqual(clientError.operationID, "downloadAsset")
        }
    }

    func testOpenThumbnailAndPlaybackHideSlug() async throws {
        let client = Client(serverURL: serverURL, transport: FailingTransport())
        do {
            _ = try await client.openThumbnail(id: "a1", size: .preview, options: .init(sharedLinkSlug: slug))
            XCTFail("expected an error")
        } catch { assertClean(error) }
        do {
            _ = try await client.openVideoPlayback(id: "a1", options: .init(sharedLinkKey: key))
            XCTFail("expected an error")
        } catch { assertClean(error) }
    }

    func testResumableDownloadHidesLink() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("redact-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let client = Client(serverURL: serverURL, accessToken: "token", transport: FailingTransport())
        for link in [Client.SharedLinkAccess.key(key), .slug(slug)] {
            do {
                _ = try await client.resumableDownload(
                    id: "a1", to: dir.appendingPathComponent("f.bin"), source: .original(), sharedLink: link)
                XCTFail("expected an error")
            } catch { assertClean(error) }
        }
    }

    func testGeneratedCallHidesKey() async throws {
        let client = Client(serverURL: serverURL, apiKey: "api-key", transport: FailingTransport())
        do {
            _ = try await client.getAssetInfo(path: .init(id: "a1"), query: .init(key: key, slug: slug))
            XCTFail("expected an error")
        } catch { assertClean(error) }
    }

    func testDroppedBodyHidesKey() async throws {
        let client = Client(serverURL: serverURL, apiKey: "api-key", transport: DroppingTransport())
        let media = try await client.openOriginal(id: "a1", options: .init(sharedLinkKey: key))
        do {
            _ = try await Data(collecting: media.body, upTo: 1 << 20)
            XCTFail("expected an error")
        } catch {
            assertClean(error)
            XCTAssertEqual((error as? URLError)?.code, .cannotConnectToHost)
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("redact-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            _ = try await client.resumableDownload(
                id: "a1", to: dir.appendingPathComponent("f.bin"), source: .videoPlayback, sharedLink: .key(key))
            XCTFail("expected an error")
        } catch {
            assertClean(error)
            XCTAssertEqual((error as? URLError)?.code, .cannotConnectToHost)
        }
    }

    /// Answers 200 with an HTML page, as a login proxy in front of Immich might.
    private struct HTMLTransport: ClientTransport {
        func send(
            _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
        ) async throws -> (HTTPResponse, HTTPBody?) {
            var response = HTTPResponse(status: .ok)
            response.headerFields[.contentType] = "text/html"
            return (response, HTTPBody("<html>sign in</html>"))
        }
    }

    func testDecodeErrorNeedsTheHelper() async throws {
        let client = Client(serverURL: serverURL, apiKey: "api-key", transport: HTMLTransport())
        do {
            _ = try await client.getAssetInfo(path: .init(id: "a1"), query: .init(key: key))
            XCTFail("expected an error")
        } catch {
            // The runtime builds this one after the middlewares are done, so only the public helper cleans it.
            assertClean(ImmichAPI.redactingSecrets(error))
        }
    }

    /// The package's own JSON helpers clean decode errors themselves, so callers don't need the public helper for
    /// them. The download helpers take any content type, so they have no decode step to fail.
    func testConvenienceDecodeErrorsAreRedacted() async throws {
        let client = Client(serverURL: serverURL, apiKey: "api-key", transport: HTMLTransport())
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("redact-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("up.jpg")
        try Data([1, 2, 3]).write(to: file)
        var smart = Components.Schemas.SmartSearchDto()
        smart.query = "beach"

        let calls: [(String, @Sendable () async throws -> Void)] = [
            ("searchAssetPages", { _ = try await client.searchAssetPages().all() }),
            ("searchSmartPages", { [smart] in _ = try await client.searchSmartPages(smart).all() }),
            ("uploadAsset(data:)", { _ = try await client.uploadAsset(data: Data([1]), filename: "a.jpg", createdAt: Date()) }),
            ("uploadAsset(fileURL:)", { _ = try await client.uploadAsset(fileURL: file) }),
            ("uploadMissing", {
                let results = await client.uploadMissing(fileURLs: [file])
                if case .failed(let error) = results.first?.outcome { throw error }
            }),
        ]
        for (name, call) in calls {
            do {
                try await call()
                XCTFail("\(name): expected an error")
            } catch {
                assertClean(error)
                if !(error is ClientError) { XCTFail("\(name): expected a ClientError, got \(type(of: error))") }
            }
        }
    }

    func testDownloadInputsKeepTheirType() async throws {
        let client = Client(serverURL: serverURL, transport: FailingTransport())
        do {
            _ = try await client.openThumbnail(id: "a1", options: .init(sharedLinkKey: key, sharedLinkSlug: slug))
            XCTFail("expected an error")
        } catch {
            let input = try XCTUnwrap((error as? ClientError)?.operationInput as? Operations.ViewAsset.Input)
            XCTAssertEqual(input.query.key, "REDACTED")
            XCTAssertEqual(input.query.slug, "REDACTED")
            XCTAssertEqual(input.path.id, "a1")
        }
    }

    func testGeneratedDownloadBodyIsRedacted() async throws {
        let client = Client(serverURL: serverURL, apiKey: "api-key", transport: DroppingTransport())
        let response = try await client.playAssetVideo(path: .init(id: "a1"), query: .init(key: key))
        guard case .ok(let ok) = response else { return XCTFail("expected 200") }
        do {
            _ = try await Data(collecting: try ok.body.any, upTo: 1 << 20)
            XCTFail("expected an error")
        } catch { assertClean(error) }
    }

    func testPercentEncodedPassword() async throws {
        let base = URL(string: "https://viewer:a-b%40c%3Ahunter2-pw@photos.example.com")!
        let client = Client(serverURL: base, apiKey: "api-key", transport: FailingTransport())
        do {
            _ = try await client.openOriginal(id: "a1")
            XCTFail("expected an error")
        } catch {
            let text = String(describing: error)
            XCTAssertFalse(text.contains("hunter2-pw"), text)
            XCTAssertFalse(text.contains("a-b"), text)
        }
    }

    func testRedactsURLsThatDoNotParse() {
        XCTAssertEqual(SecretRedaction.redact(urlString: "http://[::1"), "REDACTED")
        XCTAssertEqual(
            SecretRedaction.redact(urlString: "https://h.test/a?size=preview&key=abc&Key=x&slug=s"),
            "https://h.test/a?size=preview&key=REDACTED&Key=x&slug=REDACTED")
        XCTAssertEqual(SecretRedaction.redact(urlString: "https://h.test/a"), "https://h.test/a")
    }

    func testOtherErrorsPassThrough() {
        let error = ImmichError.unexpectedStatus(404, operation: "downloadAsset")
        XCTAssertEqual(String(describing: SecretRedaction.redact(error)), String(describing: error))
    }
}
