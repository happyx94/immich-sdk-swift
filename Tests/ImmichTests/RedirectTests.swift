import Foundation
import HTTPTypes
import OpenAPIRuntime
import OpenAPIURLSession
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import Immich

/// Follows real redirects against scripts/redirect_test_server.py. Skipped unless REDIRECT_TEST_SERVER is set to
/// the redirecting server's base URL, for example `http://127.0.0.1:8091`.
final class RedirectTests: XCTestCase {
    private func serverURL() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        guard let value = env["REDIRECT_TEST_SERVER"], let url = URL(string: value) else {
            // The CI workflow sets REDIRECT_TEST_REQUIRED so a missing server fails instead of skipping.
            if env["REDIRECT_TEST_REQUIRED"] == "1" {
                XCTFail("REDIRECT_TEST_SERVER must be set in CI")
            }
            throw XCTSkip("REDIRECT_TEST_SERVER not set")
        }
        return url
    }

    private func echoedHeaders(_ transport: any ClientTransport, path: String) async throws -> [String: String] {
        let request = HTTPRequest(
            method: .get, scheme: nil, authority: nil, path: path,
            headerFields: [
                .immichAPIKey: "k", .authorization: "Bearer t", .proxyAuthorization: "Basic p", .cookie: "c=1",
                .accept: "application/json",
            ])
        let (response, body) = try await transport.send(request, body: nil, baseURL: try serverURL(), operationID: "probe")
        XCTAssertEqual(response.status, .ok)
        let data = try await Data(collecting: XCTUnwrap(body), upTo: 1 << 20)
        return try JSONDecoder().decode([String: String].self, from: data)
    }

    func testCrossOriginRedirectDropsCredentials() async throws {
        // /cross goes to another port, /cross-host to another host name for the same machine.
        for path in ["/cross", "/cross-host"] {
            let headers = try await echoedHeaders(ImmichAPI.defaultTransport(), path: path)
            XCTAssertEqual(headers["x-served-by"], "b", path)
            XCTAssertNil(headers["x-api-key"], path)
            XCTAssertNil(headers["authorization"], path)
            XCTAssertNil(headers["proxy-authorization"], path)
            XCTAssertNil(headers["cookie"], path)
            XCTAssertEqual(headers["accept"], "application/json", path)
        }
    }

    func testSameOriginRedirectKeepsCredentials() async throws {
        let headers = try await echoedHeaders(ImmichAPI.defaultTransport(), path: "/same")
        XCTAssertEqual(headers["x-served-by"], "a")
        XCTAssertEqual(headers["x-api-key"], "k")
        XCTAssertEqual(headers["authorization"], "Bearer t")
    }

    func testOpenThumbnailRedirectKeepsQueryAndIfNoneMatch() async throws {
        // The server redirects the thumbnail to the original and only answers 200 if the shared link key and the
        // If-None-Match header both arrive there.
        let client = Client(serverURL: try serverURL(), transport: ImmichAPI.defaultTransport())
        let media = try await client.openThumbnail(
            id: "a5", size: .fullsize, options: .init(sharedLinkKey: "k", ifNoneMatch: "\"x\""))
        let body = try await Data(collecting: media.body, upTo: 1 << 20)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "full")
        XCTAssertEqual(media.contentType, "image/jpeg")
    }

    /// Not an assertion: logs what a plain URLSessionTransport forwards, for comparison. Runs only with
    /// REDIRECT_TEST_BASELINE=1.
    func testPlainTransportBaseline() async throws {
        guard ProcessInfo.processInfo.environment["REDIRECT_TEST_BASELINE"] == "1" else {
            throw XCTSkip("REDIRECT_TEST_BASELINE not set")
        }
        let headers = try await echoedHeaders(URLSessionTransport(), path: "/cross")
        print("plain URLSessionTransport cross-origin redirect forwarded:", headers.keys.sorted())
    }
}
