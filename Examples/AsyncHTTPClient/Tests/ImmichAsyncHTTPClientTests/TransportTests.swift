import Foundation
import HTTPTypes
import Immich
import OpenAPIRuntime
import XCTest

@testable import ImmichAsyncHTTPClient

/// Checks that don't need a server.
final class TransportTests: XCTestCase {
    func testRequestURLJoinsBasePathAndQuery() throws {
        let base = URL(string: "https://photos.example.com/api")!
        let request = HTTPRequest(method: .get, scheme: nil, authority: nil, path: "/assets/a%20b/original?edited=true")
        let url = try ImmichAsyncHTTPClientTransport.requestURL(for: request, baseURL: base)
        XCTAssertEqual(url.absoluteString, "https://photos.example.com/api/assets/a%20b/original?edited=true")
    }

    func testRequestURLWithTrailingSlashAndPort() throws {
        let base = URL(string: "http://10.0.0.2:2283/immich/api/")!
        let request = HTTPRequest(method: .post, scheme: nil, authority: nil, path: "/assets")
        let url = try ImmichAsyncHTTPClientTransport.requestURL(for: request, baseURL: base)
        XCTAssertEqual(url.absoluteString, "http://10.0.0.2:2283/immich/api/assets")
    }

    func testRedirectTargets() {
        let from = URL(string: "https://a.example.com/api/assets/1/original")!
        XCTAssertEqual(
            ImmichAsyncHTTPClientTransport.redirectTarget(status: 302, location: "/x", from: from)?.absoluteString,
            "https://a.example.com/x")
        XCTAssertEqual(
            ImmichAsyncHTTPClientTransport.redirectTarget(status: 308, location: "https://b.example.com/y", from: from)?
                .absoluteString,
            "https://b.example.com/y")
        XCTAssertNil(ImmichAsyncHTTPClientTransport.redirectTarget(status: 200, location: "/x", from: from))
        XCTAssertNil(ImmichAsyncHTTPClientTransport.redirectTarget(status: 304, location: "/x", from: from))
        XCTAssertNil(ImmichAsyncHTTPClientTransport.redirectTarget(status: 302, location: nil, from: from))
        XCTAssertNil(ImmichAsyncHTTPClientTransport.redirectTarget(status: 302, location: "file:///etc/hosts", from: from))
        XCTAssertNil(ImmichAsyncHTTPClientTransport.redirectTarget(status: 302, location: "ftp://b.example.com/", from: from))
    }

    func testCredentialsDroppedOnlyAcrossOrigins() {
        let fields: HTTPFields = [
            .immichAPIKey: "k", .authorization: "Bearer t", .proxyAuthorization: "Basic p", .cookie: "c=1",
            .range: "bytes=5-", .origin: "http://photos.example.com",
        ]
        let original = URL(string: "http://photos.example.com/api/assets/1/original")!

        let same = ImmichAsyncHTTPClientTransport.redirectedFields(
            fields, to: URL(string: "http://photos.example.com/other")!, from: original)
        XCTAssertEqual(same, fields)

        // http to https on the same host keeps them, like the default transport.
        let upgraded = ImmichAsyncHTTPClientTransport.redirectedFields(
            fields, to: URL(string: "https://photos.example.com/other")!, from: original)
        XCTAssertEqual(upgraded, fields)

        for target in ["http://cdn.example.com/x", "http://photos.example.com:8080/x", "https://photos.example.com:8443/x"] {
            let other = ImmichAsyncHTTPClientTransport.redirectedFields(fields, to: URL(string: target)!, from: original)
            XCTAssertNil(other[.immichAPIKey], target)
            XCTAssertNil(other[.authorization], target)
            XCTAssertNil(other[.proxyAuthorization], target)
            XCTAssertNil(other[.cookie], target)
            XCTAssertNil(other[.origin], target)
            XCTAssertEqual(other[.range], "bytes=5-", target)
        }
    }

    func testRedirectMethodRules() {
        let fields: HTTPFields = [.contentType: "application/json", .contentLength: "2", .accept: "*/*"]
        var postSeeOther = Hop(method: .post, fields: fields, hasBody: true)
        postSeeOther.redirect(status: 303)
        XCTAssertEqual(postSeeOther.method, .get)
        XCTAssertFalse(postSeeOther.keepsBody)
        XCTAssertNil(postSeeOther.fields[.contentType])
        XCTAssertNil(postSeeOther.fields[.contentLength])
        XCTAssertEqual(postSeeOther.fields[.accept], "*/*")

        var postFound = Hop(method: .post, fields: fields, hasBody: true)
        postFound.redirect(status: 302)
        XCTAssertEqual(postFound.method, .get)

        var putFound = Hop(method: .put, fields: fields, hasBody: true)
        putFound.redirect(status: 302)
        XCTAssertEqual(putFound.method, .put)
        XCTAssertTrue(putFound.keepsBody)

        var postTemporary = Hop(method: .post, fields: fields, hasBody: true)
        postTemporary.redirect(status: 307)
        XCTAssertEqual(postTemporary.method, .post)
        XCTAssertTrue(postTemporary.keepsBody)
        XCTAssertEqual(postTemporary.fields, fields)

        var headSeeOther = Hop(method: .head, fields: [:], hasBody: false)
        headSeeOther.redirect(status: 303)
        XCTAssertEqual(headSeeOther.method, .head)
        XCTAssertFalse(headSeeOther.keepsBody)
    }
}
