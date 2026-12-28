import Foundation
import HTTPTypes
import OpenAPIRuntime
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import Immich

/// Records requests and answers each one with a canned response.
actor StubTransport: ClientTransport {
    struct Recorded: Sendable {
        var request: HTTPRequest
        var baseURL: URL
        var body: Data?
    }

    private(set) var requests: [Recorded] = []
    private let status: HTTPResponse.Status
    private let json: String

    init(status: HTTPResponse.Status = .ok, json: String) {
        self.status = status
        self.json = json
    }

    func send(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var data: Data?
        if let body { data = try await Data(collecting: body, upTo: 1 << 20) }
        requests.append(Recorded(request: request, baseURL: baseURL, body: data))
        var response = HTTPResponse(status: status)
        response.headerFields[.contentType] = "application/json"
        return (response, HTTPBody(json))
    }
}

let serverVersionJSON = #"{"major":4,"minor":0,"patch":1,"featureLevel":1}"#

final class ImmichTests: XCTestCase {
    func testAPIURLAppendsAPI() {
        XCTAssertEqual(
            ImmichAPI.apiURL(for: URL(string: "https://photos.example.com")!).absoluteString,
            "https://photos.example.com/api")
        XCTAssertEqual(
            ImmichAPI.apiURL(for: URL(string: "https://photos.example.com/")!).absoluteString,
            "https://photos.example.com/api")
        XCTAssertEqual(
            ImmichAPI.apiURL(for: URL(string: "https://example.com/immich")!).absoluteString,
            "https://example.com/immich/api")
    }

    func testAPIURLKeepsExistingAPI() {
        XCTAssertEqual(
            ImmichAPI.apiURL(for: URL(string: "https://photos.example.com/api")!).absoluteString,
            "https://photos.example.com/api")
        XCTAssertEqual(
            ImmichAPI.apiURL(for: URL(string: "http://10.0.0.5:2283/api")!).absoluteString,
            "http://10.0.0.5:2283/api")
    }

    func testAPIURLDropsQueryAndFragment() {
        XCTAssertEqual(
            ImmichAPI.apiURL(for: URL(string: "https://photos.example.com/?a=1#x")!).absoluteString,
            "https://photos.example.com/api")
    }

    func testVersionIsSet() {
        XCTAssertTrue(ImmichAPI.version.hasPrefix("v"))
    }

    func testAPIKeyHeaderAndDecoding() async throws {
        let transport = StubTransport(json: serverVersionJSON)
        let client = Client(
            serverURL: URL(string: "https://photos.example.com")!,
            apiKey: "test-key",
            transport: transport)

        let version = try await client.getServerVersion().ok.body.json
        XCTAssertEqual(version.major, 4)
        XCTAssertEqual(version.patch, 1)

        let sentRequests = await transport.requests
        let sent = try XCTUnwrap(sentRequests.first)
        XCTAssertEqual(sent.request.headerFields[.immichAPIKey], "test-key")
        XCTAssertNil(sent.request.headerFields[.authorization])
        XCTAssertEqual(sent.request.method, .get)
        XCTAssertEqual(sent.request.path, "/server/version")
        XCTAssertEqual(sent.baseURL.absoluteString, "https://photos.example.com/api")
    }

    func testBearerToken() async throws {
        let transport = StubTransport(json: serverVersionJSON)
        let client = Client(
            serverURL: URL(string: "https://photos.example.com")!,
            accessToken: "session",
            transport: transport)

        _ = try await client.getServerVersion()

        let sentRequests = await transport.requests
        let sent = try XCTUnwrap(sentRequests.first)
        XCTAssertEqual(sent.request.headerFields[.authorization], "Bearer session")
        XCTAssertNil(sent.request.headerFields[.immichAPIKey])
    }

    func testUndocumentedStatus() async throws {
        let transport = StubTransport(status: .unauthorized, json: #"{"message":"Invalid API key"}"#)
        let client = Client(
            serverURL: URL(string: "https://photos.example.com")!,
            apiKey: "bad",
            transport: transport)

        let output = try await client.getServerVersion()
        guard case .undocumented(let status, _) = output else {
            return XCTFail("expected undocumented, got \(output)")
        }
        XCTAssertEqual(status, 401)
    }

    /// The spec marks face.person as `anyOf: [Person, null]`; scripts/prepare-spec.swift keeps it as an optional.
    func testNullableReferenceDecodes() async throws {
        let json = """
            [
              {"id": "f1", "boundingBoxX1": 1, "boundingBoxX2": 2, "boundingBoxY1": 3, "boundingBoxY2": 4,
               "imageWidth": 100, "imageHeight": 80, "person": null},
              {"id": "f2", "boundingBoxX1": 1, "boundingBoxX2": 2, "boundingBoxY1": 3, "boundingBoxY2": 4,
               "imageWidth": 100, "imageHeight": 80,
               "person": {"id": "p1", "name": "Ada", "isHidden": false, "otherPeople": [], "sharedBy": [],
                          "sharedWith": [], "updatedAt": "2026-01-02T03:04:05.000Z"}}
            ]
            """
        let transport = StubTransport(json: json)
        let client = Client(
            serverURL: URL(string: "https://photos.example.com")!,
            apiKey: "k",
            transport: transport)

        let faces = try await client.getFaces(query: .init(id: "asset-1")).ok.body.json
        XCTAssertEqual(faces.count, 2)
        XCTAssertNil(faces[0].person)
        XCTAssertEqual(faces[1].person?.name, "Ada")
        XCTAssertNotNil(faces[1].person?.updatedAt)

        let sentRequests = await transport.requests
        let sent = try XCTUnwrap(sentRequests.first)
        XCTAssertEqual(sent.request.path, "/faces?id=asset-1")
    }

    func testDateTranscoder() throws {
        let transcoder = ImmichDateTranscoder()
        let withMillis = try transcoder.decode("2026-01-02T03:04:05.250Z")
        let plain = try transcoder.decode("2026-01-02T03:04:05Z")
        XCTAssertEqual(withMillis.timeIntervalSince(plain), 0.25, accuracy: 0.001)
        XCTAssertEqual(try transcoder.encode(plain), "2026-01-02T03:04:05.000Z")
        XCTAssertThrowsError(try transcoder.decode("yesterday"))
    }

    func testUploadAsset() async throws {
        let transport = StubTransport(
            status: .created, json: #"{"id":"0b0c7d3e-6d0e-4b8f-9c55-2f1a2b3c4d5e","status":"created"}"#)
        let client = Client(
            serverURL: URL(string: "https://photos.example.com")!,
            apiKey: "k",
            transport: transport)

        let created = try XCTUnwrap(ImmichDateTranscoder().decode("2026-01-02T03:04:05.000Z") as Date?)
        let result = try await client.uploadAsset(
            data: Data("fake jpeg".utf8), filename: "IMG_0001.jpg", createdAt: created, isFavorite: true)
        XCTAssertEqual(result.id, "0b0c7d3e-6d0e-4b8f-9c55-2f1a2b3c4d5e")
        XCTAssertFalse(result.isDuplicate)

        let sentRequests = await transport.requests
        let sent = try XCTUnwrap(sentRequests.first)
        XCTAssertEqual(sent.request.method, .post)
        XCTAssertEqual(sent.request.path, "/assets")
        XCTAssertTrue(sent.request.headerFields[.contentType]?.hasPrefix("multipart/form-data; boundary=") ?? false)
        let body = String(decoding: try XCTUnwrap(sent.body), as: UTF8.self)
        XCTAssertTrue(body.contains(#"filename="IMG_0001.jpg"; name="assetData""#), body)
        XCTAssertTrue(body.contains("fake jpeg"))
        XCTAssertTrue(body.contains(#"name="fileCreatedAt""#))
        XCTAssertTrue(body.contains("2026-01-02T03:04:05.000Z"))
        XCTAssertTrue(body.contains(#"name="isFavorite""#))
    }

    func testUploadDuplicate() async throws {
        let transport = StubTransport(
            status: .ok, json: #"{"id":"0b0c7d3e-6d0e-4b8f-9c55-2f1a2b3c4d5e","status":"duplicate"}"#)
        let client = Client(
            serverURL: URL(string: "https://photos.example.com")!,
            apiKey: "k",
            transport: transport)
        let result = try await client.uploadAsset(data: Data("x".utf8), filename: "a.jpg", createdAt: Date())
        XCTAssertTrue(result.isDuplicate)
    }

    // MARK: Middleware order

    func testAuthMiddlewareRunsBeforeCustomMiddlewares() async throws {
        let transport = StubTransport(json: serverVersionJSON)
        let seen = HeaderRecorder()
        let client = Client(
            serverURL: URL(string: "https://photos.example.com")!,
            apiKey: "test-key",
            transport: transport,
            middlewares: [seen, OverrideKey(value: "override")])

        _ = try await client.getServerVersion()

        let recorded = await seen.apiKeys
        XCTAssertEqual(recorded, ["test-key"], "custom middleware should see the key already set")
        let sentRequests = await transport.requests
        XCTAssertEqual(sentRequests.first?.request.headerFields[.immichAPIKey], "override")
    }

    func testBearerMiddlewareRunsBeforeCustomMiddlewares() async throws {
        let transport = StubTransport(json: serverVersionJSON)
        let seen = HeaderRecorder()
        let client = Client(
            serverURL: URL(string: "https://photos.example.com")!,
            accessToken: "session",
            transport: transport,
            middlewares: [seen])

        _ = try await client.getServerVersion()

        let recorded = await seen.authorizations
        XCTAssertEqual(recorded, ["Bearer session"])
    }

    // MARK: Redirects

    func testSameOriginRedirectKeepsCredentials() throws {
        let original = URL(string: "https://photos.example.com/api/assets/1/original")!
        let redirected = request("https://photos.example.com:443/api/assets/1/download")
        let result = ImmichAPI.redirectedRequest(redirected, from: original)
        XCTAssertEqual(result.value(forHTTPHeaderField: "x-api-key"), "k")
        XCTAssertEqual(result.value(forHTTPHeaderField: "Authorization"), "Bearer t")
        XCTAssertEqual(result.value(forHTTPHeaderField: "Cookie"), "c=1")
        XCTAssertEqual(result.value(forHTTPHeaderField: "Accept"), "application/json")
    }

    func testCrossOriginRedirectDropsCredentials() throws {
        let original = URL(string: "https://photos.example.com/api/assets/1/original")!
        for target in [
            "https://cdn.example.net/file",  // other host
            "https://photos.example.com:8443/file",  // other port
            "http://photos.example.com/file",  // https to http
            "http://photos.example.com:443/file",
            "https://PHOTOS.example.com.evil.test/file",
        ] {
            let result = ImmichAPI.redirectedRequest(request(target), from: original)
            XCTAssertNil(result.value(forHTTPHeaderField: "x-api-key"), target)
            XCTAssertNil(result.value(forHTTPHeaderField: "Authorization"), target)
            XCTAssertNil(result.value(forHTTPHeaderField: "Proxy-Authorization"), target)
            XCTAssertNil(result.value(forHTTPHeaderField: "Cookie"), target)
            XCTAssertEqual(result.value(forHTTPHeaderField: "Accept"), "application/json", target)
        }
    }

    func testHostCaseDoesNotChangeOrigin() {
        let original = URL(string: "https://Photos.Example.com/api")!
        let result = ImmichAPI.redirectedRequest(request("https://photos.example.com/api/x"), from: original)
        XCTAssertEqual(result.value(forHTTPHeaderField: "x-api-key"), "k")
    }

    func testHTTPToHTTPSUpgradeOnSameHostKeepsCredentials() {
        let original = URL(string: "http://photos.example.com/api/x")!
        let kept = ImmichAPI.redirectedRequest(request("https://photos.example.com/api/x"), from: original)
        XCTAssertEqual(kept.value(forHTTPHeaderField: "x-api-key"), "k")
        let otherHost = ImmichAPI.redirectedRequest(request("https://other.example.com/api/x"), from: original)
        XCTAssertNil(otherHost.value(forHTTPHeaderField: "x-api-key"))
        let otherPort = ImmichAPI.redirectedRequest(request("https://photos.example.com:8443/x"), from: original)
        XCTAssertNil(otherPort.value(forHTTPHeaderField: "x-api-key"))
    }

    func testUnparseableOriginDropsCredentials() {
        let original = URL(string: "file:///tmp/x")!
        let result = ImmichAPI.redirectedRequest(request("file:///tmp/y"), from: original)
        XCTAssertNil(result.value(forHTTPHeaderField: "x-api-key"))
    }

    func testMissingOriginalDropsCredentials() {
        let result = ImmichAPI.redirectedRequest(request("https://photos.example.com/x"), from: nil)
        XCTAssertNil(result.value(forHTTPHeaderField: "x-api-key"))
    }

    func testDelegateUsesOriginalRequestOrigin() throws {
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: URLRequest(url: URL(string: "https://photos.example.com/api/x")!))
        let response = try XCTUnwrap(
            HTTPURLResponse(
                url: URL(string: "https://photos.example.com/api/x")!, statusCode: 302, httpVersion: nil,
                headerFields: ["Location": "https://cdn.example.net/file"]))
        let delegate = CredentialStrippingRedirectDelegate()
        let box = RequestBox()
        delegate.urlSession(
            session, task: task, willPerformHTTPRedirection: response,
            newRequest: request("https://cdn.example.net/file")
        ) { box.value = $0 }
        task.cancel()
        let result = try XCTUnwrap(box.value)
        XCTAssertNil(result.value(forHTTPHeaderField: "x-api-key"))
        XCTAssertEqual(result.url?.host, "cdn.example.net")
    }

    func testDelegateResolvesRelativeLocationAgainstResponseURL() throws {
        // FoundationNetworking resolves "original?..." against the server root. The delegate follows RFC 3986.
        let session = URLSession(configuration: .ephemeral)
        let start = URL(string: "https://photos.example.com/api/assets/a5/thumbnail?key=k&size=fullsize")!
        let task = session.dataTask(with: URLRequest(url: start))
        let response = try XCTUnwrap(
            HTTPURLResponse(url: start, statusCode: 302, httpVersion: nil, headerFields: ["Location": "original?key=k"]))
        let delegate = CredentialStrippingRedirectDelegate()
        let box = RequestBox()
        var wrong = request("https://photos.example.com/original?key=k")
        wrong.setValue("\"x\"", forHTTPHeaderField: "If-None-Match")
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: wrong) {
            box.value = $0
        }
        task.cancel()
        let result = try XCTUnwrap(box.value)
        XCTAssertEqual(result.url?.absoluteString, "https://photos.example.com/api/assets/a5/original?key=k")
        XCTAssertEqual(result.value(forHTTPHeaderField: "x-api-key"), "k")
        XCTAssertEqual(result.value(forHTTPHeaderField: "If-None-Match"), "\"x\"")

        // A relative Location can't move credentials to another origin either.
        let other = try XCTUnwrap(
            HTTPURLResponse(
                url: start, statusCode: 302, httpVersion: nil, headerFields: ["Location": "//cdn.example.net/file"]))
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: other, newRequest: wrong) {
            box.value = $0
        }
        let stripped = try XCTUnwrap(box.value)
        XCTAssertEqual(stripped.url?.host, "cdn.example.net")
        XCTAssertNil(stripped.value(forHTTPHeaderField: "x-api-key"))

        // An absolute Location leaves the system's request alone, for example an https upgrade.
        let absolute = try XCTUnwrap(
            HTTPURLResponse(
                url: start, statusCode: 302, httpVersion: nil,
                headerFields: ["Location": "http://photos.example.com/api/assets/a5/original"]))
        delegate.urlSession(
            session, task: task, willPerformHTTPRedirection: absolute,
            newRequest: request("https://photos.example.com/api/assets/a5/original")
        ) { box.value = $0 }
        XCTAssertEqual(try XCTUnwrap(box.value).url?.scheme, "https")
    }

    func testRedirectSafeSessionHasStrippingDelegate() {
        XCTAssertTrue(ImmichAPI.redirectSafeSession.delegate is CredentialStrippingRedirectDelegate)
    }

    private func request(_ url: String) -> URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        request.setValue("k", forHTTPHeaderField: "x-api-key")
        request.setValue("Bearer t", forHTTPHeaderField: "Authorization")
        request.setValue("p", forHTTPHeaderField: "Proxy-Authorization")
        request.setValue("c=1", forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }
}

final class RequestBox: @unchecked Sendable {
    var value: URLRequest?
}

actor HeaderRecorder: ClientMiddleware {
    private(set) var apiKeys: [String] = []
    private(set) var authorizations: [String] = []

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        if let key = request.headerFields[.immichAPIKey] { apiKeys.append(key) }
        if let auth = request.headerFields[.authorization] { authorizations.append(auth) }
        return try await next(request, body, baseURL)
    }
}

struct OverrideKey: ClientMiddleware {
    var value: String

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var request = request
        request.headerFields[.immichAPIKey] = value
        return try await next(request, body, baseURL)
    }
}
