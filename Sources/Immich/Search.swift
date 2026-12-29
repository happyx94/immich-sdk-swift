import Foundation
import OpenAPIRuntime

extension Client {
    /// Pages through `searchAssets` (`POST /search/metadata`), one page of assets per element.
    ///
    /// ```swift
    /// for try await page in client.searchAssetPages(.init(size: 500)) {
    ///     for asset in page { print(asset.originalFileName) }
    /// }
    /// ```
    ///
    /// Requests are made as you iterate, so breaking out of the loop stops paging. Works with both request shapes
    /// Immich accepts: the cursor-based one (`filter`, `orderBy`, `cursor`; Immich v3.2 and newer for metadata
    /// search) and the older flat fields with page numbers. Leave `cursor` and `page` unset; the sequence fills them
    /// in.
    public func searchAssetPages(_ query: Components.Schemas.MetadataSearchDto = .init()) -> AssetSearchPages {
        let cursorShaped = query.filter != nil || query.orderBy != nil || query.cursor != nil
        return AssetSearchPages(operation: "searchAssets", cursorShaped: cursorShaped) { token in
            var query = query
            token?.apply(to: &query)
            return try await SecretRedaction.redacting {
                switch try await self.searchAssets(body: .json(query)) {
                case .ok(let ok): return try ok.body.json.assets
                case .undocumented(let status, _): throw ImmichError.unexpectedStatus(status, operation: "searchAssets")
                }
            }
        }
    }

    /// Pages through `searchSmart` (`POST /search/smart`), one page of assets per element. Needs machine learning
    /// enabled on the server. See ``searchAssetPages(_:)`` for how paging works.
    ///
    /// Smart search with `filter` set only pages on Immich v4. On v3.2 to v3.x the server returns the first page with
    /// no next token, so the sequence ends there and you get at most `size` results; use the flat fields on those
    /// servers. A server that answers a `filter` request with a page number gets
    /// ``ImmichPagingError/Code/unsupportedPaging`` after the first page, since page numbers can't be sent back
    /// together with `filter`.
    public func searchSmartPages(_ query: Components.Schemas.SmartSearchDto) -> AssetSearchPages {
        let cursorShaped = query.filter != nil || query.cursor != nil
        return AssetSearchPages(operation: "searchSmart", cursorShaped: cursorShaped) { token in
            var query = query
            token?.apply(to: &query)
            return try await SecretRedaction.redacting {
                switch try await self.searchSmart(body: .json(query)) {
                case .ok(let ok): return try ok.body.json.assets
                case .undocumented(let status, _): throw ImmichError.unexpectedStatus(status, operation: "searchSmart")
                }
            }
        }
    }
}

/// An async sequence of search result pages, from ``Client/searchAssetPages(_:)`` or ``Client/searchSmartPages(_:)``.
///
/// Each element is one page of assets. The sequence ends after the page the server says is the last one. It can be
/// iterated more than once; each iteration starts again from the first page.
public struct AssetSearchPages: AsyncSequence, Sendable {
    public typealias Element = [Components.Schemas.AssetResponseDto]

    typealias Fetch = @Sendable (PageToken?) async throws -> Components.Schemas.SearchAssetResponseDto

    let operation: String
    let cursorShaped: Bool
    let fetch: Fetch

    init(operation: String, cursorShaped: Bool, fetch: @escaping Fetch) {
        self.operation = operation
        self.cursorShaped = cursorShaped
        self.fetch = fetch
    }

    public func makeAsyncIterator() -> Iterator {
        Iterator(operation: operation, cursorShaped: cursorShaped, fetch: fetch)
    }

    /// Collects every page into one array. Fine for small result sets; for a whole library, iterate instead.
    public func all() async throws -> [Components.Schemas.AssetResponseDto] {
        var assets: [Components.Schemas.AssetResponseDto] = []
        for try await page in self { assets += page }
        return assets
    }

    public struct Iterator: AsyncIteratorProtocol {
        let operation: String
        let cursorShaped: Bool
        let fetch: Fetch
        var next: PageToken?
        var seen: Set<PageToken> = []
        var done = false

        init(operation: String, cursorShaped: Bool, fetch: @escaping Fetch) {
            self.operation = operation
            self.cursorShaped = cursorShaped
            self.fetch = fetch
        }

        public mutating func next() async throws -> Element? {
            if done { return nil }
            let response: Components.Schemas.SearchAssetResponseDto
            do {
                try Task.checkCancellation()
                response = try await fetch(next)
            } catch {
                done = true
                throw error
            }
            do {
                if let token = try PageToken(response, operation: operation) {
                    // Immich rejects page numbers mixed with filter, orderBy or cursor.
                    if case .page = token, cursorShaped {
                        throw ImmichPagingError(.unsupportedPaging, operation: operation)
                    }
                    // A server that hands back a token it already gave would loop forever.
                    guard seen.insert(token).inserted else {
                        throw ImmichPagingError(.repeatedPage, operation: operation)
                    }
                    next = token
                } else {
                    done = true
                }
            } catch {
                done = true
                throw error
            }
            return response.items
        }
    }
}

/// Errors from ``AssetSearchPages``. Check ``code`` to tell them apart.
public struct ImmichPagingError: Error, Sendable, Hashable, CustomStringConvertible {
    /// What went wrong. More codes may be added later.
    public struct Code: RawRepresentable, Sendable, Hashable {
        public var rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        /// The server returned a next-page token it had already returned, so paging would never end.
        public static let repeatedPage = Code(rawValue: "repeatedPage")
        /// The server returned a `nextPage` that isn't a page number.
        public static let invalidNextPage = Code(rawValue: "invalidNextPage")
        /// The server answered a cursor-shaped request (`filter`, `orderBy` or `cursor` set) with a page number,
        /// which it won't accept back together with those fields. Usually a server too old for cursor paging on this
        /// endpoint.
        public static let unsupportedPaging = Code(rawValue: "unsupportedPaging")
    }

    public var code: Code
    /// The generated operation that was paging, for example `searchAssets`.
    public var operation: String
    /// The offending `nextPage` value, for ``Code/invalidNextPage``.
    public var value: String?

    public init(_ code: Code, operation: String, value: String? = nil) {
        self.code = code
        self.operation = operation
        self.value = value
    }

    public var description: String {
        switch code {
        case .repeatedPage:
            return "Immich returned the same next page twice for \(operation)"
        case .invalidNextPage:
            return "Immich returned a nextPage that isn't a page number for \(operation): \(value ?? "")"
        case .unsupportedPaging:
            return "Immich answered a filter, orderBy or cursor request to \(operation) with page numbers"
        default:
            return "Immich paging failed for \(operation): \(code.rawValue)"
        }
    }
}

/// Where the next page starts. Immich answers a cursor-shaped request with `nextCursor` and a request with the
/// older flat fields with `nextPage`, never both.
enum PageToken: Hashable, Sendable {
    case cursor(String)
    case page(Int)

    init?(_ response: Components.Schemas.SearchAssetResponseDto, operation: String) throws {
        if let cursor = response.nextCursor, !cursor.isEmpty {
            self = .cursor(cursor)
            return
        }
        guard let raw = legacyNextPage(response) else { return nil }
        guard let page = Int(raw), page >= 1 else {
            throw ImmichPagingError(.invalidNextPage, operation: operation, value: raw)
        }
        self = .page(page)
    }

    func apply<Query: PagedSearchQuery>(to query: inout Query) {
        switch self {
        case .cursor(let cursor): query.cursor = cursor
        case .page(let page): setLegacyPage(&query, page)
        }
    }
}

// `page` and `nextPage` are deprecated in Immich's spec but still how the older request shape pages. Going through
// protocols keeps the deprecation warnings out of the build for this one internal use.

protocol PagedSearchQuery {
    var cursor: String? { get set }
    var page: Int? { get set }
}

extension Components.Schemas.MetadataSearchDto: PagedSearchQuery {}
extension Components.Schemas.SmartSearchDto: PagedSearchQuery {}

protocol LegacyPagedResponse {
    var nextPage: String? { get }
}

extension Components.Schemas.SearchAssetResponseDto: LegacyPagedResponse {}

private func setLegacyPage<Query: PagedSearchQuery>(_ query: inout Query, _ page: Int) {
    query.page = page
}

private func legacyNextPage<Response: LegacyPagedResponse>(_ response: Response) -> String? {
    response.nextPage
}
