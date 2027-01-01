# immich-sdk-swift

[![CI](https://github.com/happyx94/immich-sdk-swift/actions/workflows/ci.yml/badge.svg)](https://github.com/happyx94/immich-sdk-swift/actions/workflows/ci.yml)
[![Integration](https://github.com/happyx94/immich-sdk-swift/actions/workflows/integration.yml/badge.svg)](https://github.com/happyx94/immich-sdk-swift/actions/workflows/integration.yml)
[![Swift versions](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fhappyx94%2Fimmich-sdk-swift%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/happyx94/immich-sdk-swift)
[![Platforms](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fhappyx94%2Fimmich-sdk-swift%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/happyx94/immich-sdk-swift)

Unofficial Swift client for the [Immich](https://immich.app) API, generated from Immich's OpenAPI spec with
[swift-openapi-generator](https://github.com/apple/swift-openapi-generator) and regenerated when Immich releases.

immich-sdk-swift by Lu Labs, maintained by [@happyx94](https://github.com/happyx94). Not affiliated with or
endorsed by the Immich project or FUTO.

Most Swift apps for Immich hand-write the few endpoints they need. This is the whole API, typed, async/await, plus a
small layer for auth, Immich's date format and uploads. It runs on Apple platforms, Linux and Android.

## Install

```swift
dependencies: [
    .package(url: "https://github.com/happyx94/immich-sdk-swift", from: "0.1.20"),
],
targets: [
    .target(name: "MyApp", dependencies: [.product(name: "Immich", package: "immich-sdk-swift")]),
]
```

Needs Swift 6.0 or newer (Xcode 16). macOS 13, iOS 16, tvOS 16, watchOS 9, visionOS 1, or Linux. It also works on
Android with the official Swift SDK for Android (CI runs the tests on an emulator with Swift 6.4.4 for each release). Dependencies
are Apple's `swift-openapi-runtime`, `swift-openapi-urlsession` and `swift-http-types`.

## Versions

Each release is generated from one Immich release. Use the one that matches your server; nearby server versions
usually work since Immich rarely removes fields.

| immich-sdk-swift | Immich API |
| --- | --- |
| 0.1.0 to 0.1.20 | v4.0.1 |

The version is also in code: `ImmichAPI.version`.

Versioning while on v0: regenerating for a new Immich release bumps the minor version (0.1.0 to 0.2.0), changes to
the hand-written code bump the patch version.

## Usage

```swift
import Foundation
import Immich

let client = Client(
    serverURL: URL(string: "https://photos.example.com")!,
    apiKey: ProcessInfo.processInfo.environment["IMMICH_API_KEY"]!
)

// Every endpoint is a method; the output is an enum of documented responses.
let albums = try await client.getAllAlbums().ok.body.json
for album in albums {
    print(album.albumName, album.assetCount)
}

// Uploads take a multipart body part by part, so there's a helper.
let upload = try await client.uploadAsset(fileURL: URL(fileURLWithPath: "IMG_0001.jpg"))
print(upload.id, upload.isDuplicate ? "already there" : "created")

// Download the original to disk, and a thumbnail into memory.
try await client.downloadAsset(id: upload.id, to: URL(fileURLWithPath: "IMG_0001-copy.jpg"))
let thumbnail = try await client.assetThumbnail(id: upload.id, size: .preview)

// Search results come in pages; this fetches them as you go.
for try await page in client.searchAssetPages(.init(size: 500)) {
    for asset in page { print(asset.originalFileName) }
}
```

`.ok` and friends throw if the server sent a different status. To handle errors yourself, switch on the output:

```swift
switch try await client.getMyUser() {
case .ok(let ok):
    print(try ok.body.json.email)
case .undocumented(let status, _):
    print("HTTP", status)  // 401 for a bad key
}
```

The server URL can be given with or without `/api`. API keys come from Account Settings > API Keys in the web UI.
To use a session token from `login` instead, create the client with `Client(serverURL:accessToken:)`; for the public
endpoints (`pingServer`, `login`) use `Client(serverURL:)`. `Client` is also available as `ImmichClient` if the name
clashes with something in your app.

`uploadAsset(fileURL:)` reads the file in chunks as it's sent, so it doesn't load it into memory first. On Apple
platforms the request streams; on Linux, URLSession collects the whole request before sending, so pass the
AsyncHTTPClient transport from `Examples/AsyncHTTPClient` there for large videos. To choose the file name or dates
yourself, pass `ImmichAPI.fileBody(at:)` to `uploadAsset(body:filename:createdAt:)`. If the file changes size
mid-upload, the upload throws `FileChangedDuringUploadError` rather than sending part of it.

Before sending, `uploadAsset(fileURL:)` reads the file once to compute its SHA-1 and sends it as `x-immich-checksum`.
If the server already has that file, it skips storing and processing it and answers with a duplicate (`isDuplicate`
is true and `id` is the existing asset). The file is still sent; to avoid that, use `uploadMissing`. Pass
`sendChecksum: false` to skip the extra read; the server still spots duplicates itself after the upload.

`uploadMissing(fileURLs:)` hashes each file, asks the server which ones it already has with `checkBulkUpload` (500
files per request by default) and uploads only the rest, two at a time by default. The next batch is hashed while
the current one is checked and uploaded. It returns one result per file:
`.uploaded(id:)`, `.alreadyOnServer(id:isTrashed:)` or `.failed(error)`. It doesn't throw; if the task is cancelled,
files it didn't get to come back as `.failed(CancellationError())`. A file that changes after it was hashed fails
with `FileChangedDuringUploadError` instead of being uploaded.

```swift
let results = await client.uploadMissing(fileURLs: urls)
for result in results {
    if case .failed(let error) = result.outcome {
        print(result.fileURL.lastPathComponent, error)
    }
}
```

`uploadDirectory(at:options:)` does the same for a folder. By default it picks the image and video types Immich
accepts, directly in the folder, and skips hidden files. `include` and `exclude` take glob patterns (`*.jpg`,
`2024/**`, `IMG_*.jpg`); a pattern without a `/` matches names at any depth, and an excluded folder is not entered.
Symlinks are skipped. `ImmichAPI.findFiles(in:options:)` returns the list without uploading.

```swift
let results = try await client.uploadDirectory(
    at: photos, options: .init(recursive: true, exclude: ["@eaDir", "**/thumbs/**"]))
```

To see what would happen first, `dryRunUploadMissing(fileURLs:)` and `dryRunUploadDirectory(at:options:)` hash and
check the same files but send nothing. Each file comes back as `.wouldUpload`, `.alreadyOnServer(id:isTrashed:)` or
`.failed(error)`. Identical files all read `.wouldUpload`, although a real run sends one of them. These are
separate methods with their own result type so that existing `switch` statements over `UploadMissingResult` keep
compiling.

```swift
let preview = try await client.dryRunUploadDirectory(at: photos, options: .init(recursive: true))
let toSend = preview.filter { if case .wouldUpload = $0.outcome { true } else { false } }
print("\(toSend.count) of \(preview.count) files would be uploaded")
```

Both report upload progress if you ask: `uploadAsset(fileURL:progress:)` gets the bytes sent for the file, and
`uploadMissing(fileURLs:onResult:onProgress:)` also gets running totals for the whole call (`allBytesSent`, and
`allBytesQueued`, which grows as each batch is checked). Calls come at most once per 1% of a file (and at least
256 KiB apart) plus once at the end, and never overlap `onResult`. On Apple platforms with the default transport,
progress follows the bytes URLSession reports as sent (it uses the checksum to find the request), and the end comes
once the server has accepted the upload. Elsewhere it
counts the file bytes handed to the transport as the body is read: close to the network where the request streams
(AsyncHTTPClient), but with URLSession on Linux and Android the whole request is collected first, so there it tracks
reading the file.

```swift
let results = await client.uploadMissing(fileURLs: urls, onResult: nil) { p in
    print(p.fileURL.lastPathComponent, p.file.fractionCompleted, p.allBytesSent, p.allBytesQueued)
}
```

`downloadAsset(id:to:)` writes to a temporary file next to the destination and moves it into place when it's complete,
so a failed download never leaves a partial file at the destination. On Apple platforms it streams; on Linux, URLSession
loads the whole response into memory first, so pass the AsyncHTTPClient transport from `Examples/AsyncHTTPClient` if you
need streaming there.

`downloadAsset(id:to:progress:)` and `assetThumbnail(id:size:progress:)` report download progress: bytes received
and the `Content-Length` (`totalBytes` is nil when the server sent none, or when more arrives than announced because a
proxy compressed the response). Calls come at most once per 1% (and at least 256 KiB apart), plus once when the whole
body has arrived, on the task running the download, one at a time. On Apple platforms that follows the network. With
URLSession on Linux and Android the response is complete before the first chunk is handed over, so progress there
runs to the end right after the transfer.

```swift
try await client.downloadAsset(id: id, to: destination) { p in
    print(p.bytesReceived, p.fractionCompleted ?? 0)
}
```

`downloadVideoPlayback(id:to:)` gets a video's playback file (the transcoded version if Immich made one), with the
same progress option.

For big files on a flaky connection, `resumableDownload(id:to:source:progress:)` keeps what it got in
`destination.part` and asks only for the rest next time (`Range` plus `If-Range`, so a file that changed on the server
starts over). It checks the final size before moving the file into place. Immich supports ranges for originals and
playback videos. It needs a transport that streams: URLSession on Linux and Android delivers the body only once it
has all arrived, so use the AsyncHTTPClient transport from `Examples/AsyncHTTPClient` there if you want resuming.
Pass `sharedLink: .key(key)` or `.slug(slug)` to download through a shared link with no API key; it resumes the same
way.

```swift
while true {
    do {
        try await client.resumableDownload(id: id, to: destination, source: .videoPlayback)
        break
    } catch is URLError, is IncompleteDownloadError {
        try await Task.sleep(for: .seconds(5))
    }
}
```

`openOriginal(id:options:progress:)`, `openThumbnail(id:size:options:progress:)` and
`openVideoPlayback(id:options:progress:)` hand you the body as an `HTTPBody` with its ETag, content type, length,
modification date and file name. `DownloadOptions` picks the edited version, a shared link (`sharedLinkKey` or
`sharedLinkSlug`, so no API key is needed) and an `ifNoneMatch` ETag; if the file is unchanged the call throws
`NotModifiedError`:

```swift
do {
    let media = try await client.openThumbnail(id: id, size: .preview, options: .init(ifNoneMatch: cachedETag))
    let data = try await Data(collecting: media.body, upTo: 16 << 20)
    cache(data, etag: media.etag)
} catch is NotModifiedError {
    // keep the cached copy
}
```

`searchAssetPages(_:)` and `searchSmartPages(_:)` follow Immich's paging for you: `nextCursor` for the newer request
shape (`filter`, `orderBy`, `cursor`) and `nextPage` for the older flat fields. The newer shape needs Immich v3.2 for
metadata search and v4 for smart search. On v3.2 to v3.x, smart search with `filter` set returns the first page with
no next token, so you get at most `size` results; use the flat fields there. Requests go out as you iterate, so
stopping the loop stops paging. `.all()` collects every page into one array.

`syncStream(_:options:)` reads the sync stream Immich's mobile app uses (`POST /sync/stream`, JSON lines) as an async
sequence of `SyncEvent` values: the type, the ack and the line itself. `decode(_:)` turns the data into the matching
generated type, such as `Components.Schemas.SyncAssetV2` for `AssetV2`. A full stream ends with `SyncCompleteV1`; a
body that ends without it throws `ImmichSyncError` with code `.incomplete` after the events that did arrive, so you
know to open it again. On `SyncResetV1`, clear what you stored, ack it and start over. Add the ack of every event,
including `SyncAckV1` lines, to a `SyncAcks`. It keeps what the server would keep, the last ack per type, so a request
stays well under the server's limit of 1000, and `ackSync(_:)` sends them. Sync needs a session token
(`Client(serverURL:accessToken:)`); an API key gets a 403. With URLSession on Linux and Android the events arrive only
once the server has sent the whole stream; the AsyncHTTPClient transport reads them as they come.

```swift
var acks = SyncAcks()
do {
    for try await event in session.syncStream([.authUsersV1, .assetsV2]) {
        switch event.type {
        case .assetV2:
            let asset = try event.decode(Components.Schemas.SyncAssetV2.self)
            store(asset)
        case .assetDeleteV1:
            remove(try event.decode(Components.Schemas.SyncAssetDeleteV1.self).assetId)
        default:
            break
        }
        acks.add(event.ack)
    }
} catch {
    try? await session.ackSync(&acks)  // what was stored before the error still counts
    throw error
}
try await session.ackSync(&acks)
```

`assetThumbnail(id:size:)` wraps `viewAsset` and returns the image bytes (WebP or JPEG, depending on the server's
settings). Immich makes thumbnails in a background job, so right after an upload it can return an error until that
job has run.

The API key or token goes out as a header on every request. The default transport follows redirects but drops
`x-api-key`, `Authorization`, `Proxy-Authorization` and `Cookie` when a redirect leaves the server's origin (scheme,
host and port), so credentials never reach another host. If you pass your own `URLSessionTransport`, give its session a
`CredentialStrippingRedirectDelegate` to keep that behavior. It's still best to point the client at the server's final
https URL.

If you build the client with the generated `Client.init(serverURL:configuration:transport:middlewares:)`, pass
`configuration: ImmichAPI.configuration`. Immich sends dates with milliseconds, which the runtime's default date
transcoder rejects.

## Streaming on Linux and Android

URLSession on Linux and Android collects whole requests and responses, so progress there jumps to the end and
`resumableDownload` has nothing to resume after a dropped connection. `Examples/AsyncHTTPClient` has a small
AsyncHTTPClient transport that streams both ways and follows redirects with the same credential rules as the default
transport. It's a separate package so apps that don't need it never fetch SwiftNIO. Copy its one source file into your
app, or see its README.

```swift
let client = Client(serverURL: url, apiKey: key, transport: ImmichAsyncHTTPClientTransport())
```

## What's generated and what isn't

`Sources/Immich/Generated` is generator output from the spec in `spec/`, unchanged except for three fixes applied to a
working copy of the spec first (see `scripts/prepare-spec.swift`):

- `contentEncoding: base64url` is dropped, because the generator's parser rejects it.
- Properties typed `anyOf: [X, null]` become plain optionals. Without this the generator drops them, so fields
  like `AssetResponseDto.stack` and `AssetFaceResponseDto.person` would be missing. The catch: a nil value is left
  out of a request instead of sent as `null`, so you can't reset `avatarColor` to the default through
  `updateMyUser`.
- Binary responses declared as `application/octet-stream` accept any content type. Immich sends the real type
  (`image/jpeg`, `video/mp4`), which the generated client would otherwise reject.

The hand-written parts are `Client+Immich.swift` (auth, URL handling, dates), `RedirectSafety.swift`, `Upload.swift`,
`FileBody.swift`, `Checksum.swift`, `Download.swift`, `Search.swift` and `Sync.swift`.

## Development

```sh
swift test                                   # unit tests, no server needed
./scripts/regenerate.sh v4.0.1               # regenerate for an Immich tag
IMMICH_TEST_URL=http://127.0.0.1:2283 swift test --filter IntegrationTests   # needs a throwaway server
```

The integration test signs up an admin if the server has none, so never point it at a server you care about. CI runs
it against the pinned Immich release using Immich's own docker compose file. A scheduled workflow opens a pull request
when Immich releases a new version.

## License

Apache-2.0. See [LICENSE](LICENSE). The copy of Immich's OpenAPI spec in `spec/` stays under Immich's license (see
[spec/README.md](spec/README.md)) and isn't compiled into the library. Immich is a trademark of its owners; this
project just talks to its API.
