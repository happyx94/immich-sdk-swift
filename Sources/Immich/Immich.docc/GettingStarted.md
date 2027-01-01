# Getting started

Connect with an API key, call endpoints, upload and download assets.

## Overview

### Add the package

```swift
.package(url: "https://github.com/happyx94/immich-sdk-swift", from: "0.1.20"),
```

Then add `.product(name: "Immich", package: "immich-sdk-swift")` to your target. Pick the release that matches your
server's Immich version.

### Connect

Create an API key under Account Settings > API Keys in the Immich web UI. The server URL works with or without
`/api`.

```swift
let client = Client(serverURL: URL(string: "https://photos.example.com")!, apiKey: apiKey)
```

To use a session token from `login` instead, use ``Client/init(serverURL:accessToken:transport:middlewares:)``. For
the public endpoints such as `pingServer` and `login`, use ``Client/init(serverURL:transport:middlewares:)``.
``ImmichClient`` is the same type, for apps where `Client` clashes with another name.

If you call the generated initializer yourself, pass `configuration: ImmichAPI.configuration`. Immich sends dates
with milliseconds, which the runtime's default date transcoder rejects.

### Call an endpoint

`.ok` and the other response accessors throw if the server sent a different status:

```swift
for album in try await client.getAllAlbums().ok.body.json {
    print(album.albumName, album.assetCount)
}
```

To handle other statuses yourself, switch on the output:

```swift
switch try await client.getMyUser() {
case .ok(let ok):
    print(try ok.body.json.email)
case .undocumented(let status, _):
    print("HTTP", status)  // 401 for a bad key
}
```

### Upload and download

Uploads are multipart, so ``Client`` has helpers that build the body:

```swift
let upload = try await client.uploadAsset(fileURL: URL(fileURLWithPath: "IMG_0001.jpg"))
print(upload.id, upload.isDuplicate ? "already there" : "created")

try await client.downloadAsset(id: upload.id, to: URL(fileURLWithPath: "IMG_0001-copy.jpg"))
let thumbnail = try await client.assetThumbnail(id: upload.id, size: .preview)
```

``Client/uploadAsset(fileURL:isFavorite:sendChecksum:)`` reads the file in chunks as it's sent instead of loading it
into memory. On Apple platforms the request streams; on Linux, URLSession collects the whole request before sending, so
pass the AsyncHTTPClient transport from `Examples/AsyncHTTPClient` there for large videos. To set the file name or dates
yourself, pass ``ImmichAPI/fileBody(at:chunkSize:)`` to
``Client/uploadAsset(body:filename:createdAt:modifiedAt:isFavorite:checksum:)``.

``Client/uploadAsset(fileURL:isFavorite:sendChecksum:)`` also reads the file once beforehand for its SHA-1 and sends
that as `x-immich-checksum`, so a server that already has the file skips storing it and answers with a duplicate.
Pass `sendChecksum: false` to skip the extra read. To avoid sending files the server has at all, use
``Client/uploadMissing(fileURLs:isFavorite:batchSize:maxConcurrentUploads:onResult:)``. It hashes the files, asks
`checkBulkUpload` which ones are new and uploads only those, a few at a time, returning one
``Client/UploadMissingResult`` per file. Both have overloads that also report bytes sent:
``Client/uploadAsset(fileURL:isFavorite:sendChecksum:progress:)`` and
``Client/uploadMissing(fileURLs:isFavorite:batchSize:maxConcurrentUploads:onResult:onProgress:)``.
To check what would be sent without sending anything, use
``Client/dryRunUploadMissing(fileURLs:batchSize:onResult:)`` or
``Client/dryRunUploadDirectory(at:options:batchSize:onResult:)``.

``Client/downloadAsset(id:to:edited:)`` writes the original to a temporary file next to the destination and moves it
into place once it's complete. If the download fails, the destination is left as it was. On Apple platforms it streams;
on Linux, URLSession loads the whole response into memory first, so pass the AsyncHTTPClient transport from
`Examples/AsyncHTTPClient` if you need streaming there.

``Client/assetThumbnail(id:size:edited:maxBytes:)`` returns the thumbnail, preview or full-size image as `Data` (WebP
or JPEG, depending on the server's settings). Immich makes these in a background job, so right after an upload it can
fail until the job has run.

To stream a file yourself, or to use a shared link or an ETag, use ``Client/openOriginal(id:options:progress:)``,
``Client/openThumbnail(id:size:options:progress:)`` or ``Client/openVideoPlayback(id:options:progress:)``. They return
a ``Client/AssetMedia`` with the body and its `ETag`, type, size and file name. ``Client/DownloadOptions`` picks the
edited version, a shared link key or slug, and an `If-None-Match` ETag; an unchanged file throws ``NotModifiedError``:

```swift
let media = try await client.openThumbnail(id: id, size: .preview)
let data = try await Data(collecting: media.body, upTo: 16 << 20)
// Later: skip the download if it hasn't changed.
do {
    let fresh = try await client.openThumbnail(id: id, size: .preview, options: .init(ifNoneMatch: media.etag))
    // use fresh.body
} catch is NotModifiedError {
    // keep the cached copy
}
```

### Search

Search results come in pages. ``Client/searchAssetPages(_:)`` and ``Client/searchSmartPages(_:)`` return an
``AssetSearchPages`` sequence that fetches the next page as you iterate:

```swift
var query = Components.Schemas.MetadataSearchDto(size: 500)
query.orderBy = .init(direction: .desc, field: .fileCreatedAt)
for try await page in client.searchAssetPages(query) {
    for asset in page { print(asset.originalFileName) }
}
```

It follows `nextCursor` for the newer request shape (`filter`, `orderBy`, `cursor`) and `nextPage` for the older flat
fields. The newer shape needs Immich v3.2 for metadata search and v4 for smart search. On v3.2 to v3.x, smart search
with `filter` set returns only the first page, so use the flat fields there. Leave `cursor` and `page` unset.
Breaking out of the loop stops paging, and ``AssetSearchPages/all()`` collects every page into one array.

### Redirects

The API key or token goes out as a header on every request. The default transport drops `x-api-key`,
`Authorization`, `Proxy-Authorization` and `Cookie` when a redirect leaves the server's origin. If you pass your own
`URLSessionTransport`, give its session a ``CredentialStrippingRedirectDelegate`` to keep that.
