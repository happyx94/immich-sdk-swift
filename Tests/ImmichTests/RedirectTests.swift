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
        guard let value = ProcessInfo.processInfo.environment["REDIRECT_TEST_SERVER"], let url = URL(string: value)
        else { throw XCTSkip("REDIRECT_TEST_SERVER not set") }
        return url
    }

    private func echoedHeaders(_ transport: any ClientTransport, path: String) async throws -> [String: String] {
        let request = HTTPRequest(
            method: .get, scheme: nil, authority: nil, path: path,
            headerFields: [.immichAPIKey: "k", .authorization: "Bearer t", .cookie: "c=1", .accept: "application/json"])
        let (response, body) = try await transport.send(request, body: nil, baseURL: try serverURL(), operationID: "probe")
        XCTAssertEqual(response.status, .ok)
        let data = try await Data(collecting: XCTUnwrap(body), upTo: 1 << 20)
        return try JSONDecoder().decode([String: String].self, from: data)
    }

    func testCrossOriginRedirectDropsCredentials() async throws {
        let headers = try await echoedHeaders(ImmichAPI.defaultTransport(), path: "/cross")
        XCTAssertNil(headers["x-api-key"])
        XCTAssertNil(headers["authorization"])
        XCTAssertNil(headers["cookie"])
        XCTAssertEqual(headers["accept"], "application/json")
    }

    func testSameOriginRedirectKeepsCredentials() async throws {
        let headers = try await echoedHeaders(ImmichAPI.defaultTransport(), path: "/same")
        XCTAssertEqual(headers["x-api-key"], "k")
        XCTAssertEqual(headers["authorization"], "Bearer t")
    }

    /// Not an assertion: logs what a plain URLSessionTransport forwards, for comparison.
    func testPlainTransportBaseline() async throws {
        let headers = try await echoedHeaders(URLSessionTransport(), path: "/cross")
        print("plain URLSessionTransport cross-origin redirect forwarded:", headers.keys.sorted())
    }
}
