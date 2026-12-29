import Foundation

extension ImmichAPI {
    /// The image and video extensions Immich v4.0.1 accepts (`server/src/utils/mime-types.ts`), lower case and without the dot. Sidecar files (`.xmp`)
    /// are not in the list. ``findFiles(in:options:)`` keeps these when ``WalkOptions/extensions`` is empty.
    public static let defaultMediaExtensions: [String] = [
        "3fr", "3gp", "3gpp", "ari", "arw", "avi", "avif", "bmp", "cap", "cin", "cr2", "cr3", "crw", "dcr",
        "dng", "erf", "fff", "flv", "gif", "heic", "heif", "hif", "iiq", "insp", "insv", "jfif", "jp2", "jpe",
        "jpeg", "jpg", "jxl", "k25", "kdc", "m2t", "m2ts", "m4v", "mkv", "mov", "mp4", "mpe", "mpeg", "mpg",
        "mpo", "mrw", "mts", "mxf", "nef", "nrw", "orf", "ori", "pef", "png", "psd", "raf", "raw", "rw2",
        "rwl", "sr2", "srf", "srw", "svg", "tif", "tiff", "ts", "vob", "webm", "webp", "wmv", "x3f",
    ]

    /// Which files ``ImmichAPI/findFiles(in:options:)`` and
    /// ``Client/uploadDirectory(at:options:isFavorite:batchSize:maxConcurrentUploads:onResult:onProgress:)`` pick
    /// from a directory. The defaults pick the media files directly in the directory, skipping hidden ones.
    ///
    /// Patterns in ``include`` and ``exclude`` are matched against the path relative to the directory, with `/`
    /// between names on every platform. A pattern without a `/` is matched against the file or directory name
    /// alone, so `*.jpg` matches at any depth; a pattern with a `/` is matched against the whole relative path
    /// (`2024/*/*.jpg`). A leading or trailing `/` is ignored. Syntax: `*` matches any run of characters other than
    /// `/`, `?` one character other than `/`, `[abc]`, `[a-z]` and `[!abc]` one character from (or not from) the
    /// set, and `**` as a whole path segment matches zero or more directories. There is no escape character.
    /// Matching is case-sensitive and works on Unicode scalars.
    public struct WalkOptions: Sendable, Hashable {
        /// Also picks files in subdirectories, at any depth.
        public var recursive: Bool
        /// If not empty, keeps only files that match at least one pattern. Checked on files only, never on
        /// directories.
        public var include: [String]
        /// Drops files that match any pattern. A directory that matches is not entered at all.
        public var exclude: [String]
        /// Also picks files and enters directories whose name starts with `.`. By default they are skipped.
        public var includeHidden: Bool
        /// Keeps only files with one of these extensions; a leading `.` is ignored, A-Z match either case, and empty
        /// entries are dropped. Empty means ``ImmichAPI/defaultMediaExtensions``.
        public var extensions: [String]
        /// Turns the extension filter off; ``extensions`` is ignored.
        public var anyExtension: Bool

        public init(
            recursive: Bool = false,
            include: [String] = [],
            exclude: [String] = [],
            includeHidden: Bool = false,
            extensions: [String] = [],
            anyExtension: Bool = false
        ) {
            self.recursive = recursive
            self.include = include
            self.exclude = exclude
            self.includeHidden = includeHidden
            self.extensions = extensions
            self.anyExtension = anyExtension
        }
    }

    /// Thrown for an ``WalkOptions/include`` or ``WalkOptions/exclude`` pattern that can't be parsed, such as one
    /// with an unclosed `[`.
    public struct PatternError: Error, Sendable, Hashable, CustomStringConvertible {
        public var pattern: String

        public init(pattern: String) {
            self.pattern = pattern
        }

        public var description: String { "immich: bad pattern \"\(pattern)\"" }
    }

    /// Thrown by ``findFiles(in:options:)`` when the URL is a file, not a directory.
    public struct NotADirectoryError: Error, Sendable, Hashable, CustomStringConvertible {
        public var url: URL

        public init(url: URL) {
            self.url = url
        }

        public var description: String { "immich: \(url.path) is not a directory" }
    }

    /// Lists the files under `directory` picked by `options`, sorted by their path relative to `directory`,
    /// compared byte by byte as UTF-8. Each URL is `directory` with that relative path appended.
    ///
    /// Only regular files are picked. Symbolic links inside the directory are skipped, whether they point to files
    /// or directories; `directory` itself may be a link. An error reading `directory` or any directory it enters
    /// stops the walk and is thrown, as is a bad pattern (``PatternError``) or a `directory` that is a file
    /// (``NotADirectoryError``).
    public static func findFiles(in directory: URL, options: WalkOptions = .init()) throws -> [URL] {
        let include = try options.include.map(WalkPattern.init)
        let exclude = try options.exclude.map(WalkPattern.init)
        // Compared as UTF-8 bytes after lower-casing A-Z only, so the result doesn't depend on Unicode
        // normalization or locale rules. Empty entries are dropped.
        var extensions = Set<[UInt8]>()
        if !options.anyExtension {
            let list = options.extensions.isEmpty ? defaultMediaExtensions : options.extensions
            for e in list {
                var scalars = Array(e.unicodeScalars)
                if scalars.first == "." { scalars.removeFirst() }
                if !scalars.isEmpty { extensions.insert(asciiLowercasedUTF8(scalars[...])) }
            }
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: directory.path])
        }
        guard isDirectory.boolValue else { throw NotADirectoryError(url: directory) }

        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey]
        var found: [(rel: String, url: URL)] = []
        // `segments` is the relative path of `dir`, as Unicode scalars per name.
        func walk(_ dir: URL, _ rel: String, _ segments: [[Unicode.Scalar]]) throws {
            // corelibs Foundation lists nothing for a path that is a symlink to a directory, so list the resolved
            // path. Links inside are skipped, so only `directory` itself can be one. Returned URLs keep `directory`.
            let children = try FileManager.default.contentsOfDirectory(
                at: dir.resolvingSymlinksInPath(), includingPropertiesForKeys: keys, options: [])
            for child in children {
                let name = child.lastPathComponent
                let nameScalars = Array(name.unicodeScalars)
                if !options.includeHidden && nameScalars.first == "." { continue }
                let childRel = rel.isEmpty ? name : rel + "/" + name
                let childSegments = segments + [nameScalars]
                let values: URLResourceValues
                do {
                    values = try child.resourceValues(forKeys: Set(keys))
                } catch {
                    // An entry removed between listing and reading it is skipped, not an error.
                    if (try? child.checkResourceIsReachable()) != true { continue }
                    throw error
                }
                if values.isSymbolicLink == true { continue }
                if values.isDirectory == true {
                    if !options.recursive || WalkPattern.matchAny(exclude, childSegments) { continue }
                    try walk(dir.appendingPathComponent(name, isDirectory: true), childRel, childSegments)
                } else if values.isRegularFile == true {
                    if !options.anyExtension && !extensions.contains(fileExtension(nameScalars)) { continue }
                    if !include.isEmpty && !WalkPattern.matchAny(include, childSegments) { continue }
                    if WalkPattern.matchAny(exclude, childSegments) { continue }
                    found.append((childRel, dir.appendingPathComponent(name, isDirectory: false)))
                }
            }
        }
        try walk(directory, "", [])
        found.sort { $0.rel.utf8.lexicographicallyPrecedes($1.rel.utf8) }
        return found.map(\.url)
    }

    /// The UTF-8 bytes after the last `.` in `name`, with A-Z lower-cased, or empty if there is no dot or the only
    /// dot starts the name.
    static func fileExtension(_ name: [Unicode.Scalar]) -> [UInt8] {
        guard let dot = name.lastIndex(of: "."), dot > 0 else { return [] }
        return asciiLowercasedUTF8(name[(dot + 1)...])
    }

    static func asciiLowercasedUTF8(_ scalars: ArraySlice<Unicode.Scalar>) -> [UInt8] {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view).utf8.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }
    }
}

extension Client {
    /// Uploads the files in a directory that the server doesn't have yet: picks files with
    /// ``ImmichAPI/findFiles(in:options:)`` and passes them to
    /// ``uploadMissing(fileURLs:isFavorite:batchSize:maxConcurrentUploads:onResult:)``.
    ///
    /// The walk runs on the calling task and blocks it while it reads the disk. If the walk fails, nothing is uploaded
    /// and its error is thrown; if the task is cancelled by the time the walk ends, it throws `CancellationError` and
    /// sends nothing. Otherwise the result has one entry per picked
    /// file, in ``ImmichAPI/findFiles(in:options:)`` order, and works like `uploadMissing`: problems with single
    /// files are reported in their result, and cancelling fails the files not finished with `CancellationError`.
    /// `onProgress` is called as in
    /// ``uploadMissing(fileURLs:isFavorite:batchSize:maxConcurrentUploads:onResult:onProgress:)``.
    ///
    /// - Parameters:
    ///   - directory: The directory to walk.
    ///   - options: Which files to pick. The defaults pick the media files directly in the directory.
    ///   - isFavorite: Marks uploaded assets as favorites.
    ///   - batchSize: Files hashed and checked per `checkBulkUpload` request. Must be greater than zero.
    ///   - maxConcurrentUploads: Uploads running at the same time. Must be greater than zero.
    ///   - onResult: Called once per file, as in `uploadMissing`.
    ///   - onProgress: Called as files are sent, as in `uploadMissing`.
    public func uploadDirectory(
        at directory: URL,
        options: ImmichAPI.WalkOptions = .init(),
        isFavorite: Bool = false,
        batchSize: Int = 500,
        maxConcurrentUploads: Int = 2,
        onResult: (@Sendable (UploadMissingResult) -> Void)? = nil,
        onProgress: (@Sendable (UploadMissingProgress) -> Void)? = nil
    ) async throws -> [UploadMissingResult] {
        let files = try ImmichAPI.findFiles(in: directory, options: options)
        try Task.checkCancellation()
        return await uploadMissing(
            fileURLs: files, isFavorite: isFavorite, batchSize: batchSize,
            maxConcurrentUploads: maxConcurrentUploads, onResult: onResult, onProgress: onProgress,
            hash: { try await ImmichAPI.sha1Checksum(for: $0) })
    }
}

/// One compiled include or exclude pattern.
struct WalkPattern: Sendable {
    var segments: [[Unicode.Scalar]]
    var baseOnly: Bool

    init(_ raw: String) throws {
        var scalars = Array(raw.unicodeScalars)[...]
        while scalars.first == "/" { scalars = scalars.dropFirst() }
        while scalars.last == "/" { scalars = scalars.dropLast() }
        guard !scalars.isEmpty else { throw ImmichAPI.PatternError(pattern: raw) }
        let parts = scalars.split(separator: "/", omittingEmptySubsequences: false)
        segments = []
        for part in parts {
            let segment = Array(part)
            guard !segment.isEmpty, Self.isValid(segment) else { throw ImmichAPI.PatternError(pattern: raw) }
            segments.append(segment)
        }
        baseOnly = segments.count == 1
    }

    /// `path` is the relative path, one entry per name; its last entry is the file or directory name.
    static func matchAny(_ patterns: [WalkPattern], _ path: [[Unicode.Scalar]]) -> Bool {
        for p in patterns {
            if p.baseOnly {
                if let name = path.last, segmentMatch(p.segments[0], name) { return true }
            } else if pathMatch(p.segments[...], path[...]) {
                return true
            }
        }
        return false
    }

    private static let doubleStar: [Unicode.Scalar] = ["*", "*"]

    static func pathMatch(_ p: ArraySlice<[Unicode.Scalar]>, _ s: ArraySlice<[Unicode.Scalar]>) -> Bool {
        guard let first = p.first else { return s.isEmpty }
        if first == doubleStar {
            return pathMatch(p.dropFirst(), s) || (!s.isEmpty && pathMatch(p, s.dropFirst()))
        }
        guard let name = s.first else { return false }
        return segmentMatch(first, name) && pathMatch(p.dropFirst(), s.dropFirst())
    }

    /// Whether every `[` has a closing `]`.
    static func isValid(_ r: [Unicode.Scalar]) -> Bool {
        var i = 0
        while i < r.count {
            if r[i] == "[" {
                guard let end = classEnd(r, i) else { return false }
                i = end
            }
            i += 1
        }
        return true
    }

    /// The index of the `]` closing the class that starts at `r[i] == "["`. A `]` right after `[` or `[!` is part
    /// of the set.
    static func classEnd(_ r: [Unicode.Scalar], _ i: Int) -> Int? {
        var j = i + 1
        if j < r.count && r[j] == "!" { j += 1 }
        if j < r.count && r[j] == "]" { j += 1 }
        while j < r.count {
            if r[j] == "]" { return j }
            j += 1
        }
        return nil
    }

    static func classMatch(_ set: ArraySlice<Unicode.Scalar>, _ c: Unicode.Scalar) -> Bool {
        var set = set
        let negated = set.first == "!"
        if negated { set = set.dropFirst() }
        let s = Array(set)
        var hit = false
        var k = 0
        while k < s.count {
            if k + 2 < s.count && s[k + 1] == "-" {
                if s[k] <= c && c <= s[k + 2] { hit = true }
                k += 3
            } else {
                if s[k] == c { hit = true }
                k += 1
            }
        }
        return hit != negated
    }

    /// Matches one path segment against one pattern segment (`**` inside a segment acts like `*`).
    static func segmentMatch(_ p: [Unicode.Scalar], _ s: [Unicode.Scalar]) -> Bool {
        var pi = 0
        var si = 0
        var starP = -1
        var starS = 0
        while si < s.count {
            if pi < p.count {
                switch p[pi] {
                case "*":
                    while pi < p.count && p[pi] == "*" { pi += 1 }
                    starP = pi
                    starS = si
                    continue
                case "?":
                    pi += 1
                    si += 1
                    continue
                case "[":
                    if let end = classEnd(p, pi), classMatch(p[(pi + 1)..<end], s[si]) {
                        pi = end + 1
                        si += 1
                        continue
                    }
                default:
                    if p[pi] == s[si] {
                        pi += 1
                        si += 1
                        continue
                    }
                }
            }
            if starP < 0 { return false }
            starS += 1
            pi = starP
            si = starS
        }
        while pi < p.count && p[pi] == "*" { pi += 1 }
        return pi == p.count
    }
}
