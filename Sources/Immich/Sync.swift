import Foundation
import HTTPTypes
import OpenAPIRuntime

extension Client {
    /// Options for ``syncStream(_:options:)``.
    public struct SyncStreamOptions: Sendable, Hashable {
        /// The longest line accepted, in bytes, by default 16 MiB. A longer line stops the stream with
        /// ``ImmichSyncError/Code/lineTooLong``. Zero or less means the default.
        public var maxLineSize: Int
        /// Clears this session's sync progress first, so everything is sent again from the start.
        public var reset: Bool

        /// The default ``maxLineSize``: 16 MiB.
        public static let defaultMaxLineSize = 16 << 20

        public init(reset: Bool = false, maxLineSize: Int = SyncStreamOptions.defaultMaxLineSize) {
            self.reset = reset
            self.maxLineSize = maxLineSize
        }
    }

    /// Reads the sync stream that Immich's mobile app uses to stay up to date (`POST /sync/stream`), one
    /// ``SyncEvent`` per line.
    ///
    /// ```swift
    /// var acks = SyncAcks()
    /// for try await event in client.syncStream([.authUsersV1, .assetsV2]) {
    ///     switch event.type {
    ///     case .assetV2:
    ///         let asset = try event.decode(Components.Schemas.SyncAssetV2.self)
    ///         store(asset)
    ///     case .assetDeleteV1:
    ///         let deleted = try event.decode(Components.Schemas.SyncAssetDeleteV1.self)
    ///         remove(deleted.assetId)
    ///     default:
    ///         break
    ///     }
    ///     acks.add(event.ack)
    /// }
    /// try await client.ackSync(&acks)
    /// ```
    ///
    /// The server sends the requested types in its own fixed order. The request goes out when iteration starts, and
    /// each iteration of the returned sequence opens a new stream.
    ///
    /// The sync endpoints need a session, so create the client with an access token
    /// (`init(serverURL:accessToken:transport:middlewares:)`). With an API key the server answers 403, which throws
    /// `ImmichError.unexpectedStatus`. The response body is taken from the middleware that this package's `Client`
    /// initializers add, so a client made with the generated `init(serverURL:configuration:transport:middlewares:)`
    /// throws ``ImmichSyncError/Code/noResponseBody``.
    ///
    /// The last event of a full stream is `SyncCompleteV1`. When the server wants the client to start over, the only
    /// event is `SyncResetV1`: clear what you stored, ack it, and open the stream again. The sequence ends after
    /// either. A body that ends without one, such as a dropped connection or a server error partway, throws
    /// ``ImmichSyncError/Code/incomplete`` after the events that did arrive; those are still valid, and their acks can
    /// be sent. A cancelled task throws `CancellationError`.
    ///
    /// The server only moves its checkpoints when you send acks. Store each event, add its ack to a ``SyncAcks``, and
    /// send them with ``ackSync(_:)`` after the loop or every so often during it. Add the ack of every event,
    /// including `SyncAckV1` and `SyncCompleteV1` lines and types you don't store: `SyncAckV1` lines carry no data and
    /// only move another type's checkpoint.
    ///
    /// URLSession on Linux and Android hands over the response only once all of it has arrived, so there the first
    /// event comes after the server has finished and the whole stream sits in memory. Pass the AsyncHTTPClient
    /// transport from `Examples/AsyncHTTPClient` to read events as they arrive.
    public func syncStream(
        _ types: [Components.Schemas.SyncRequestType], options: SyncStreamOptions = .init()
    ) -> SyncStream {
        let request = Components.Schemas.SyncStreamDto(reset: options.reset ? true : nil, types: types)
        let maxLineSize = options.maxLineSize > 0 ? options.maxLineSize : SyncStreamOptions.defaultMaxLineSize
        return SyncStream(maxLineSize: maxLineSize) {
            let exchange = RangeExchange(
                operationID: Operations.GetSyncStream.id, fields: HTTPFields(), keepsBody: true)
            let output = try await SecretRedaction.redacting {
                try await RangeExchange.$current.withValue(exchange) {
                    try await self.getSyncStream(body: .json(request))
                }
            }
            switch output {
            case .ok(_):
                // The generated operation drops the JSON lines body, so it comes from the middleware instead.
                guard let body = exchange.responseBody else { throw ImmichSyncError(.noResponseBody) }
                return body.redactingErrors()
            case .undocumented(let status, _):
                throw ImmichError.unexpectedStatus(status, operation: Operations.GetSyncStream.id)
            }
        }
    }

    /// Sends the acks in `acks` (`POST /sync/ack`) and empties it on success. Does nothing when `acks` is empty.
    ///
    /// Like the stream, it needs a session token. On error `acks` is left as it was. If the server rejects an ack
    /// (a 400 such as `Invalid ack type`), every later call fails the same way until you call
    /// ``SyncAcks/removeAll()``.
    public func ackSync(_ acks: inout SyncAcks) async throws {
        if acks.isEmpty { return }
        let values = acks.values
        let output = try await SecretRedaction.redacting {
            try await self.sendSyncAck(body: .json(.init(acks: values)))
        }
        switch output {
        case .noContent(_):
            acks.removeAll()
        case .undocumented(let status, _):
            throw ImmichError.unexpectedStatus(status, operation: Operations.SendSyncAck.id)
        }
    }
}

/// One line of the sync stream, from ``Client/syncStream(_:options:)``.
public struct SyncEvent: Sendable, Hashable {
    /// The `type` field as sent, such as `AssetV2`. Use ``type`` to switch over the known ones.
    public var typeName: String
    /// The checkpoint to send back once the event is stored. Add it to a ``SyncAcks``.
    public var ack: String
    /// The whole line as JSON: `{"type": ..., "data": ..., "ack": ...}`.
    public var json: Data

    public init(typeName: String, ack: String, json: Data) {
        self.typeName = typeName
        self.ack = ack
        self.json = json
    }

    /// The event type, or nil for a type this version of the package doesn't know yet.
    public var type: Components.Schemas.SyncEntityType? {
        Components.Schemas.SyncEntityType(rawValue: typeName)
    }

    /// Decodes the `data` field, usually into the matching generated type, such as `Components.Schemas.SyncAssetV2`
    /// for `AssetV2` or `Components.Schemas.SyncAssetDeleteV1` for `AssetDeleteV1`. Dates are read the way Immich
    /// writes them, with or without milliseconds. Throws the `DecodingError` if the data doesn't fit `type`.
    public func decode<T: Decodable>(_ type: T.Type = T.self) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let string = try decoder.singleValueContainer().decode(String.self)
            return try ImmichDateTranscoder().decode(string)
        }
        return try decoder.decode(SyncEnvelope<T>.self, from: json).data
    }

    /// Whether the stream ends after this event: `SyncCompleteV1` or `SyncResetV1`.
    var endsStream: Bool {
        typeName == Components.Schemas.SyncEntityType.syncCompleteV1.rawValue
            || typeName == Components.Schemas.SyncEntityType.syncResetV1.rawValue
    }

    /// Parses one line, already trimmed and not empty.
    init(line: ArraySlice<UInt8>) throws {
        let json = Data(line)
        let header: SyncHeader
        do {
            header = try JSONDecoder().decode(SyncHeader.self, from: json)
        } catch {
            throw ImmichSyncError(.invalidLine, underlyingError: error)
        }
        guard let typeName = header.type, !typeName.isEmpty else { throw ImmichSyncError(.invalidLine) }
        self.init(typeName: typeName, ack: header.ack ?? "", json: json)
    }
}

private struct SyncHeader: Decodable {
    var type: String?
    var ack: String?
}

private struct SyncEnvelope<T: Decodable>: Decodable {
    var data: T
}

/// The events of one sync stream, from ``Client/syncStream(_:options:)``.
///
/// Each iteration opens a new stream. Breaking out of the loop stops reading.
public struct SyncStream: AsyncSequence, Sendable {
    public typealias Element = SyncEvent

    typealias Open = @Sendable () async throws -> HTTPBody

    let maxLineSize: Int
    let openBody: Open

    init(maxLineSize: Int, openBody: @escaping Open) {
        self.maxLineSize = maxLineSize
        self.openBody = openBody
    }

    public func makeAsyncIterator() -> Iterator {
        Iterator(maxLineSize: maxLineSize, openBody: openBody)
    }

    public struct Iterator: AsyncIteratorProtocol {
        let openBody: Open
        var reader: SyncLineReader
        var body: HTTPBody.AsyncIterator?
        var done = false
        /// Set when the body ended right after a last line without a newline, which was not the end of the stream.
        var incompleteNext = false

        init(maxLineSize: Int, openBody: @escaping Open) {
            self.openBody = openBody
            self.reader = SyncLineReader(limit: maxLineSize)
        }

        public mutating func next() async throws -> SyncEvent? {
            if done { return nil }
            do {
                if incompleteNext { throw ImmichSyncError(.incomplete) }
                let event = try await read()
                if event.endsStream { finish() }
                return event
            } catch {
                finish()
                throw error
            }
        }

        private mutating func finish() {
            done = true
            body = nil
        }

        private mutating func read() async throws -> SyncEvent {
            while true {
                if Task.isCancelled { throw CancellationError() }
                if let line = try reader.nextLine() {
                    if line.isEmpty { continue }
                    return try SyncEvent(line: line)
                }
                if body == nil { body = try await openBody().makeAsyncIterator() }
                let chunk: HTTPBody.ByteChunk?
                do {
                    chunk = try await body!.next()
                } catch {
                    if Task.isCancelled { throw CancellationError() }
                    throw ImmichSyncError(.incomplete, underlyingError: error)
                }
                guard let chunk else {
                    if Task.isCancelled { throw CancellationError() }
                    // A last line without a newline is still an event if it parses; any other cut-off line is
                    // dropped.
                    let rest = reader.rest()
                    if !rest.isEmpty, let event = try? SyncEvent(line: rest) {
                        if !event.endsStream { incompleteNext = true }
                        return event
                    }
                    throw ImmichSyncError(.incomplete)
                }
                reader.append(chunk)
            }
        }
    }
}

/// Splits a byte stream into lines, holding at most one line plus one chunk.
struct SyncLineReader {
    /// The longest line accepted, not counting a `\r\n` ending.
    let limit: Int
    private var buffer: [UInt8] = []
    /// Where the unread part of `buffer` starts.
    private var head = 0
    /// `buffer[head..<scanned]` has no newline.
    private var scanned = 0

    init(limit: Int) {
        self.limit = limit
    }

    mutating func append(_ chunk: ArraySlice<UInt8>) {
        if head > 0, head * 2 >= buffer.count {
            buffer.removeSubrange(0..<head)
            scanned -= head
            head = 0
        }
        buffer.append(contentsOf: chunk)
    }

    /// The next complete line without surrounding whitespace (empty for a blank line), or nil until one is buffered.
    /// Throws `lineTooLong` once a line is known to be longer than `limit`, with room for
    /// `\r\n` on top.
    mutating func nextLine() throws -> ArraySlice<UInt8>? {
        var i = Swift.max(scanned, head)
        while i < buffer.count, buffer[i] != 0x0A { i += 1 }
        let length = i < buffer.count ? i - head + 1 : buffer.count - head
        if length > limit + 2 { throw ImmichSyncError(.lineTooLong) }
        guard i < buffer.count else {
            scanned = i
            return nil
        }
        let line = buffer[head..<i]
        head = i + 1
        scanned = head
        return Self.trimmed(line)
    }

    /// What's left after the body ended, without surrounding whitespace.
    mutating func rest() -> ArraySlice<UInt8> {
        let rest = buffer[head...]
        head = buffer.count
        scanned = head
        return Self.trimmed(rest)
    }

    static func trimmed(_ bytes: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        func isSpace(_ b: UInt8) -> Bool { b == 0x20 || (0x09...0x0D).contains(b) }
        var start = bytes.startIndex
        var end = bytes.endIndex
        while start < end, isSpace(bytes[start]) { start += 1 }
        while end > start, isSpace(bytes[end - 1]) { end -= 1 }
        return bytes[start..<end]
    }
}

/// Collects the acks of received sync events and keeps what the server would keep from them: the last one added
/// for each ack type. That keeps a request well under the server's limit of 1000 acks.
///
/// Two kinds are special, following Immich's own handling. Every `SyncPendingResetV1` ack is kept, since each one
/// clears a different type. A `SyncResetV1` ack replaces everything else, pending resets included, because the server
/// stops at it and resets all sync progress.
///
/// Send them with ``Client/ackSync(_:)``.
public struct SyncAcks: Sendable, Hashable {
    private var order: [String] = []
    private var latest: [String: String] = [:]
    private var reset: String?

    public init() {}

    /// Adds each of `acks` in order.
    public init(_ acks: some Sequence<String>) {
        for ack in acks { add(ack) }
    }

    /// Records `ack`. Empty strings are ignored.
    public mutating func add(_ ack: String) {
        guard !ack.isEmpty else { return }
        let parts = ack.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        let type = String(parts[0])
        if type == Components.Schemas.SyncEntityType.syncResetV1.rawValue {
            reset = ack
            return
        }
        var key = type
        if type == Components.Schemas.SyncEntityType.syncPendingResetV1.rawValue {
            key += "|" + (parts.count > 1 ? String(parts[1]) : "")
        }
        if latest.updateValue(ack, forKey: key) == nil { order.append(key) }
    }

    /// The acks to send, in the order their types first appeared.
    public var values: [String] {
        if let reset { return [reset] }
        return order.compactMap { latest[$0] }
    }

    /// The number of acks in ``values``.
    public var count: Int { reset != nil ? 1 : order.count }

    public var isEmpty: Bool { count == 0 }

    /// Removes every ack.
    public mutating func removeAll() {
        order = []
        latest = [:]
        reset = nil
    }
}

/// Errors from ``SyncStream``. Check ``code`` to tell them apart.
public struct ImmichSyncError: Error, Sendable, CustomStringConvertible {
    /// What went wrong. More codes may be added later.
    public struct Code: RawRepresentable, Sendable, Hashable {
        public var rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        /// The stream ended without a `SyncCompleteV1` or `SyncResetV1` line, for example because the server hit an
        /// error partway or the connection dropped. When reading failed, ``ImmichSyncError/underlyingError`` has the
        /// cause. Events received before it are still valid and their acks can be sent; open the stream again to get
        /// the rest.
        public static let incomplete = Code(rawValue: "incomplete")
        /// A line was longer than ``Client/SyncStreamOptions/maxLineSize``.
        public static let lineTooLong = Code(rawValue: "lineTooLong")
        /// A line wasn't a JSON object with a `type`.
        public static let invalidLine = Code(rawValue: "invalidLine")
        /// The response body wasn't available, because the client wasn't made with this package's initializers.
        public static let noResponseBody = Code(rawValue: "noResponseBody")
    }

    public var code: Code
    /// The error that caused this one, if any: the read error for ``Code/incomplete``, the `DecodingError` for
    /// ``Code/invalidLine``.
    public var underlyingError: (any Error)?

    public init(_ code: Code, underlyingError: (any Error)? = nil) {
        self.code = code
        self.underlyingError = underlyingError
    }

    public var description: String {
        let text: String
        switch code {
        case .incomplete: text = "Immich sync stream ended before SyncCompleteV1"
        case .lineTooLong: text = "Immich sync stream line too long"
        case .invalidLine: text = "Immich sync stream line is not an event"
        case .noResponseBody:
            text = "Immich sync stream body not available; create the client with the Immich package's initializers"
        default: text = "Immich sync stream failed: \(code.rawValue)"
        }
        guard let underlyingError else { return text }
        return "\(text): \(underlyingError)"
    }
}
