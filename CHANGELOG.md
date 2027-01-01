# Changelog

## Unreleased

Still generated from Immich v4.0.1.

- `syncStream(_:options:)` reads the sync stream (`POST /sync/stream`) line by line as an async sequence of
  `SyncEvent` (type, ack and the JSON line), with `decode(_:)` for the data. The sync types are in the spec, so it
  decodes straight into the generated ones, such as `Components.Schemas.SyncAssetV2`. It stops after `SyncCompleteV1`
  or `SyncResetV1`. A stream that ends before either, including a dropped connection, throws `ImmichSyncError` with
  code `.incomplete` instead of looking like a finished sync. Lines are capped at 16 MiB by default
  (`SyncStreamOptions.maxLineSize`); `reset` starts the sync over. Checked against Immich v4.0.1.
- `SyncAcks` collects acks and keeps what Immich v4.0.1 would keep: the last ack per type, every
  `SyncPendingResetV1` ack, and only the `SyncResetV1` ack once there is one. `ackSync(_:)` sends them and empties
  the set on success.
- The generated `getSyncStream` drops the response body, so the stream is read through the middleware the `Client`
  initializers in this package add. A client made with the generated initializer throws `.noResponseBody`.
- Matches `SyncStream` and `SyncAcks` in the Go SDK (v0.1.12).

## 0.1.19

Still generated from Immich v4.0.1.

- `dryRunUploadMissing(fileURLs:batchSize:onResult:)` and `dryRunUploadDirectory(at:options:batchSize:onResult:)`
  hash the files and run the same `checkBulkUpload` batches as `uploadMissing` and `uploadDirectory`, but upload
  nothing. Results are `UploadDryRunResult`: `.wouldUpload`, `.alreadyOnServer(id:isTrashed:)` or `.failed(error)`.
- A new result type rather than a new case on `UploadMissingResult.Outcome`, so exhaustive switches in existing code
  still compile.
- Matches `DryRun` in the Go SDK (v0.1.11).

## 0.1.18

Still generated from Immich v4.0.1.

- `uploadDirectory(at:options:)` uploads the files in a folder that the server doesn't have yet, on top of
  `uploadMissing`. `ImmichAPI.findFiles(in:options:)` returns the same list without uploading.
- `ImmichAPI.WalkOptions` picks the files: `recursive`, `include` and `exclude` glob patterns (`*`, `?`, `[a-z]`,
  `[!a]`, and `**` for any number of folders), `includeHidden`, and `extensions` or `anyExtension`. By default it
  takes the image and video types Immich accepts (`ImmichAPI.defaultMediaExtensions`), directly in the folder,
  without hidden files. An excluded folder is not entered, symlinks are skipped, and results are sorted by relative
  path.
- Same rules as `UploadDir` in the Go SDK.

## 0.1.17

Still generated from Immich v4.0.1.

- The upload helpers (`uploadAsset`, `uploadMissing`) and the search pages now redact their own decode errors too.
  When the server answered with something they couldn't decode, such as a login page from a proxy, the error still
  had the server URL's password in it. Only generated calls made directly still need
  `ImmichAPI.redactingSecrets(_:)`.

## 0.1.16

Still generated from Immich v4.0.1.

- Errors no longer show shared-link keys and slugs, or a password in the server URL. They read `REDACTED` in the
  request path, the operation input and the underlying `URLError`. Error types, operation IDs and codes are unchanged.
- Covered: every error from the download helpers, plus transport errors and dropped downloads from any call on a
  client made with this package's initializers.
- New `ImmichAPI.redactingSecrets(_:)` for the rest: a generated call that fails after the response arrived, for
  example on a body it can't decode, throws an error the client never sees.

## 0.1.15

Still generated from Immich v4.0.1.

- `resumableDownload(id:to:source:sharedLink:progress:)` downloads through a shared link (`.key` or `.slug`) with no
  API key, for the original and the playback video, and resumes with `Range` the same way. The link key is not written
  to the `.part.meta` file. A partial original from a link is not resumed by a call without one, since a link always
  gets the edited version. The existing `resumableDownload(id:to:source:progress:)` is unchanged.
- Fix: on Linux and Android, a full-size `openThumbnail` that Immich redirects to the original went to `/original` at
  the server root and failed. URLSession there resolves the relative `Location` Immich sends (`original?...`) against
  the root; the default session's delegate now resolves it against the request URL.

## 0.1.14

Still generated from Immich v4.0.1.

- `openOriginal(id:options:progress:)`, `openThumbnail(id:size:options:progress:)` and
  `openVideoPlayback(id:options:progress:)` return an `AssetMedia`: the body as an `HTTPBody`, plus its ETag, content
  type, length, `Last-Modified` and file name (from `Content-Disposition`).
- They take `DownloadOptions`: `edited` (original and thumbnail), `sharedLinkKey` or `sharedLinkSlug` to fetch through
  a shared link without an API key, and `ifNoneMatch`. When the ETag still matches, the server answers 304 and the call
  throws `NotModifiedError`. Progress is reported as the body is read.
- The existing download methods are unchanged.
- `ImmichAPI.redirectSafeSession`, the default session, no longer uses a local URL cache or cookies. Every call reaches
  the server, so a conditional request gets the server's 304 instead of a cached copy. And the session cookie Immich
  sets on `login` no longer makes a client without credentials, or any other client using the shared session, act as
  that user. Authenticate with `accessToken` or an API key as before.

## 0.1.13

Still generated from Immich v4.0.1. The library itself is unchanged apart from docs.

- New `Examples/AsyncHTTPClient` package with `ImmichAsyncHTTPClientTransport`, a transport on AsyncHTTPClient that
  streams requests and responses. On Linux and Android that gives download progress that follows the network,
  `resumableDownload` that can pick up after a dropped connection, and upload progress that tracks the bytes sent
  instead of reaching the end before anything goes out.
- It follows redirects itself with the same rules as the default transport, dropping `Authorization`,
  `Proxy-Authorization`, `x-api-key` and `Cookie` when a redirect leaves the origin. AsyncHTTPClient's own redirect
  handling keeps `x-api-key`.
- It's a separate package, not a product of this one, so apps using only `Immich` don't fetch SwiftNIO and
  AsyncHTTPClient. Copy the one source file (it needs async-http-client, swift-nio, swift-http-types and
  swift-openapi-runtime) or depend on the directory by path.
- CI runs its tests against a local test server on Swift 6.0 and 6.4, and the integration job runs uploads,
  downloads and a resumed download through it against a real Immich server.

## 0.1.12

Still generated from Immich v4.0.1.

- `downloadVideoPlayback(id:to:)` and `downloadVideoPlayback(id:to:progress:)` download an asset's playback video
  (`/assets/{id}/video/playback`): the transcoded version if Immich made one, otherwise the original. A photo gets a
  404.
- `resumableDownload(id:to:source:progress:)` downloads an original or playback video to `destination.part` and picks
  up where it left off next time, with `Range` and `If-Range`. A 206 that lines up is appended, a 200 starts over,
  and the final size is checked. Immich v4.0.1 serves both with an `ETag` and supports ranges for both (Express
  `sendFile`). Thumbnails aren't covered, since they can redirect to the original.
- Resuming needs a streaming transport, so on Linux and Android use AsyncHTTPClient rather than URLSession.
- The `Client` initializers in this package add a small middleware for this. Nothing else changes for existing calls.

## 0.1.11

Still generated from Immich v4.0.1.

- Download progress. New overloads `downloadAsset(id:to:edited:progress:)` and
  `assetThumbnail(id:size:edited:maxBytes:progress:)`; the old ones are unchanged.
- Progress (`DownloadProgress`) is the bytes received and the `Content-Length`, if any. Calls come at most once per
  1% (and at least 256 KiB apart), plus once when the body is complete, on the task running the download. Values
  only go up, and a download that fails gets no final call. `fractionCompleted` is optional here, unlike on
  `UploadProgress`, because the length may not be known.
- On Apple platforms the default transport streams, so progress follows the network. URLSession on Linux and Android
  hands over the response only once it's complete.

## 0.1.10

Still generated from Immich v4.0.1.

- On Apple platforms, upload progress now follows the bytes URLSession reports as sent, instead of the bytes read
  from the file, which ran ahead of the network by the size of the send buffers. This works with the default
  transport, or any `URLSessionTransport` whose session uses `CredentialStrippingRedirectDelegate` with a serial
  delegate queue. The last call, with the whole file, comes once the server has accepted the upload. It needs the
  checksum to find the request, so uploads with `sendChecksum: false`, or two uploads of the same file at once,
  keep counting reads.
- Linux and Android are unchanged: URLSession collects the request before sending it, so progress there still
  tracks reading the file.
- Progress values only go up now. If the transport reads the body a second time, progress waits until it passes the
  last value instead of starting again from zero.
- Progress callbacks can now run on URLSession's delegate queue on Apple platforms, so keep them quick.
- The local test server takes uploads, and a new test sends a 6 MiB file through the default transport.

## 0.1.9

Still generated from Immich v4.0.1.

- Upload progress. New overloads `uploadAsset(fileURL:isFavorite:sendChecksum:progress:)` and
  `uploadMissing(fileURLs:isFavorite:batchSize:maxConcurrentUploads:onResult:onProgress:)`; the old ones are
  unchanged.
- Each upload reports the file bytes sent so far (`UploadProgress`): at most once per 1% of the file (and at least
  256 KiB apart), plus once at the end. Nothing is reported after the call returns.
- `uploadMissing` updates (`UploadMissingProgress`) also carry `allBytesSent` and `allBytesQueued` for the whole
  call. The queued total grows as each batch is checked, and a failed upload's bytes are taken back out. Progress
  and `onResult` calls never overlap.
- Progress is counted as the streamed body is read, so it works with any transport. With URLSession on Linux and
  Android the request is collected before it's sent, so there it reaches the end before the network transfer does.

## 0.1.8

Still generated from Immich v4.0.1.

- `uploadMissing(fileURLs:)` hashes the next batch while the current one is checked and uploaded, so reading files
  and sending them overlap instead of taking turns. At most two batches are held at once. `onResult:` still never
  overlaps, and every result of a batch still comes before the next batch's.
- CI runs the tests on an Android emulator (x86_64, API 28, Swift 6.4.4), including the local
  test server cases. Before, Android was build only.
- The Android job boots a fresh emulator each run instead of restoring a cached snapshot, which
  had started to hang or fail before the tests ran.
- The Android emulator tests moved out of CI into their own workflow that runs on release tags and
  by hand, and the emulator boot is retried up to three times. CI still builds the library and the
  tests for Android on every push and PR.

## 0.1.7

Still generated from Immich v4.0.1.

- `uploadMissing(fileURLs:)` uploads only the files the server doesn't have yet. It hashes each file, asks
  `checkBulkUpload` in batches of 500 (`batchSize:`) and uploads the rest two at a time (`maxConcurrentUploads:`).
  Each file gets a result: `.uploaded(id:)`, `.alreadyOnServer(id:isTrashed:)` or `.failed(error)`. Files with the
  same contents are uploaded once, and a server error fails the whole group instead of sending the same bytes
  again. `onResult:` reports each file as it finishes.
- A file that changes between hashing and upload fails with `FileChangedDuringUploadError` instead of being sent.
- `uploadAsset(fileURL:)` with the checksum on now also checks, once the file has been read, that it wasn't replaced
  by another file with the same size and date while it was sent.
- Cancelling the task stops it; files it didn't get to come back as `.failed(CancellationError())`.
- `UploadRejectedError` for files the server turns down for a reason other than a duplicate, such as
  `unsupported-format`.

## 0.1.6

Still generated from Immich v4.0.1.

- `uploadAsset(fileURL:)` sends the file's SHA-1 as `x-immich-checksum`, so the server can skip storing and
  processing a file it already has and answer with a duplicate. It reads the file once before the upload for that;
  pass `sendChecksum: false` to skip it. If the file is edited or replaced between that read and the upload, it throws
  `FileChangedDuringUploadError`.
- `uploadAsset(data:...)` and `uploadAsset(body:...)` take an optional `checksum:` (hex or base64 SHA-1).
- `ImmichAPI.sha1Checksum(of:)` for a file (read in chunks) or `Data`, for example for `checkBulkUpload`, which tells
  you which files are new before you send any.
- SHA-1 comes from CryptoKit on Apple platforms and a small built-in implementation on Linux and Android, so there
  is no new dependency.
- The new trailing parameters have defaults, so calls compile as before. Function references and DocC links that
  spell out the old signatures need the new labels.

## 0.1.5

Still generated from Immich v4.0.1.

- `uploadAsset(fileURL:)` no longer reads the whole file into memory. It reads the file in chunks as it's sent. On
  Apple platforms the request streams; on Linux, URLSession still collects it before sending.
- `ImmichAPI.fileBody(at:chunkSize:)` returns that file body, for `uploadAsset(body:...)` with your own file name or
  dates. It reopens the file each time it's read, so it can be resent.
- If the file gets shorter or longer during the upload, it throws `FileChangedDuringUploadError` instead of sending a
  cut-off file.
- Directories, FIFOs and other non-regular files now throw `NotARegularFileError` up front. Symlinks to regular files
  still work.

## 0.1.4

Still generated from Immich v4.0.1. No API changes.

- Builds for Android. `downloadAsset(id:to:edited:)` read `errno` without importing the Android module, so the
  package failed to compile with the Swift SDK for Android.
- CI builds the library and tests for Android (Swift 6.4.4 with the official SDK). Tests don't run on Android yet.

## 0.1.3

- Docs: `searchSmartPages(_:)` described older servers wrong. On Immich v3.2 to v3.x, smart search with `filter` set
  returns the first page with no next token, so the sequence ends after one page instead of throwing. README and the
  getting started article say so too.
- Tests for flat-field paging with no fields set, iterating a page-number sequence twice, and file permissions of
  downloads (they follow the process umask).

## 0.1.2

Still generated from Immich v4.0.1.

- `searchAssetPages(_:)` and `searchSmartPages(_:)` return an async sequence of result pages. They follow
  `nextCursor` (the `filter`/`orderBy`/`cursor` request shape) or `nextPage` (older flat fields), and stop with
  `ImmichPagingError` if the server repeats a page token or answers a cursor request with page numbers. `.all()`
  collects everything.
- `downloadAsset(id:to:edited:)` writes the original to disk through a temporary file and moves it into place when
  complete. A short body throws `IncompleteDownloadError` and leaves the destination as it was. Streams on Apple
  platforms; on Linux URLSession buffers the response.
- `assetThumbnail(id:size:edited:maxBytes:)` returns a thumbnail, preview or full-size image as `Data`.
- DocC catalog with a getting started article, for the hosted docs on Swift Package Index.

## 0.1.1

- The default transport drops `x-api-key`, `Authorization`, `Proxy-Authorization` and `Cookie` when a redirect leaves
  the server's origin. `CredentialStrippingRedirectDelegate` does the same for your own `URLSession`.
- Swift 6 language mode.
- Swift Package Index config and Dependabot.

## 0.1.0

First release, generated from Immich v4.0.1.

- Typed client for the whole Immich API, generated with swift-openapi-generator 1.14.4.
- `Client(serverURL:apiKey:)`, `Client(serverURL:accessToken:)` and `Client(serverURL:)`; `ImmichClient` alias.
- `ImmichDateTranscoder` for Immich's millisecond timestamps.
- `uploadAsset(data:...)`, `uploadAsset(body:...)` for streaming, and `uploadAsset(fileURL:)`.
