import Foundation

#if canImport(CryptoKit)
import CryptoKit
#endif

extension ImmichAPI {
    /// The SHA-1 of a file, hex encoded, as Immich uses it for duplicate detection.
    ///
    /// The file is read in chunks, so it doesn't have to fit in memory. Pass it to `checkBulkUpload(body:)` to find
    /// out which files the server already has before sending any of them. Symlinks are
    /// followed. Throws ``NotARegularFileError`` for a directory or other non-regular file, and
    /// ``FileChangedDuringUploadError`` if the file changes size while it's being read.
    public static func sha1Checksum(of fileURL: URL) async throws -> String {
        try await sha1Checksum(for: UploadFile(fileURL))
    }

    /// The SHA-1 of `data`, hex encoded, as Immich uses it for duplicate detection.
    public static func sha1Checksum(of data: Data) -> String {
        var hasher = SHA1Hasher()
        hasher.update(data)
        return hasher.hexDigest()
    }

    static func sha1Checksum(for file: UploadFile, chunkSize: Int = 256 * 1024) async throws -> String {
        var hasher = SHA1Hasher()
        for try await chunk in FileChunks(url: file.url, size: file.size, chunkSize: chunkSize) {
            hasher.update(chunk)
            // Hashing a large video can take seconds; let other tasks run between chunks.
            await Task.yield()
        }
        return hasher.hexDigest()
    }
}

/// SHA-1 through CryptoKit where it's available, and a small built-in version on Linux and Android, so the package
/// doesn't pull in a crypto dependency for one hash. Immich only uses it to spot duplicates.
struct SHA1Hasher {
    #if canImport(CryptoKit)
    private var inner = Insecure.SHA1()

    mutating func update<D: DataProtocol>(_ data: D) {
        inner.update(data: data)
    }

    func hexDigest() -> String {
        hexEncoded(inner.finalize())
    }
    #else
    private var inner = PortableSHA1()

    mutating func update<D: DataProtocol>(_ data: D) {
        inner.update(data)
    }

    func hexDigest() -> String {
        hexEncoded(inner.finalize())
    }
    #endif
}

func hexEncoded<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
    let digits = Array("0123456789abcdef".utf8)
    var out: [UInt8] = []
    for byte in bytes {
        out.append(digits[Int(byte >> 4)])
        out.append(digits[Int(byte & 0x0f)])
    }
    return String(decoding: out, as: UTF8.self)
}

/// Plain SHA-1 (FIPS 180-4). Compiled on every platform so the tests check it on macOS too.
struct PortableSHA1 {
    private var h: State = (
        0x6745_2301, 0xEFCD_AB89, 0x98BA_DCFE, 0x1032_5476, 0xC3D2_E1F0
    )
    private var buffer: [UInt8] = []
    private var length: UInt64 = 0

    init() {
        buffer.reserveCapacity(64)
    }

    mutating func update<D: DataProtocol>(_ data: D) {
        for region in data.regions {
            region.withUnsafeBytes { raw in
                update(raw)
            }
        }
    }

    private mutating func update(_ bytes: UnsafeRawBufferPointer) {
        length &+= UInt64(bytes.count)
        var index = 0
        if !buffer.isEmpty {
            let take = Swift.min(64 - buffer.count, bytes.count)
            buffer.append(contentsOf: bytes[0..<take])
            index = take
            if buffer.count < 64 { return }
            buffer.withUnsafeBytes { Self.compress(&h, $0) }
            buffer.removeAll(keepingCapacity: true)
        }
        while bytes.count - index >= 64 {
            Self.compress(&h, UnsafeRawBufferPointer(rebasing: bytes[index..<index + 64]))
            index += 64
        }
        if index < bytes.count {
            buffer.append(contentsOf: bytes[index...])
        }
    }

    func finalize() -> [UInt8] {
        var copy = self
        let bitLength = length &* 8
        var tail: [UInt8] = [0x80]
        let padded = (copy.buffer.count + 1) % 64
        tail += [UInt8](repeating: 0, count: padded <= 56 ? 56 - padded : 120 - padded)
        for shift in stride(from: 56, through: 0, by: -8) {
            tail.append(UInt8(truncatingIfNeeded: bitLength >> UInt64(shift)))
        }
        tail.withUnsafeBytes { copy.update($0) }
        precondition(copy.buffer.isEmpty)

        var out: [UInt8] = []
        out.reserveCapacity(20)
        for word in [copy.h.0, copy.h.1, copy.h.2, copy.h.3, copy.h.4] {
            out += [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: word >> $0) }
        }
        return out
    }

    private typealias State = (UInt32, UInt32, UInt32, UInt32, UInt32)

    private static func compress(_ h: inout State, _ chunk: UnsafeRawBufferPointer) {
        var state = h
        withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 80) { w in
            for i in 0..<16 {
                w[i] = UInt32(chunk[i * 4]) << 24 | UInt32(chunk[i * 4 + 1]) << 16
                    | UInt32(chunk[i * 4 + 2]) << 8 | UInt32(chunk[i * 4 + 3])
            }
            for i in 16..<80 {
                let x = w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]
                w[i] = x << 1 | x >> 31
            }

            var (a, b, c, d, e) = state
            @inline(__always) func round(_ f: UInt32, _ k: UInt32, _ word: UInt32) {
                let temp = (a << 5 | a >> 27) &+ f &+ e &+ k &+ word
                e = d
                d = c
                c = b << 30 | b >> 2
                b = a
                a = temp
            }
            for i in 0..<20 { round((b & c) | (~b & d), 0x5A82_7999, w[i]) }
            for i in 20..<40 { round(b ^ c ^ d, 0x6ED9_EBA1, w[i]) }
            for i in 40..<60 { round((b & c) | (b & d) | (c & d), 0x8F1B_BCDC, w[i]) }
            for i in 60..<80 { round(b ^ c ^ d, 0xCA62_C1D6, w[i]) }
            state = (state.0 &+ a, state.1 &+ b, state.2 &+ c, state.3 &+ d, state.4 &+ e)
        }
        h = state
    }
}
