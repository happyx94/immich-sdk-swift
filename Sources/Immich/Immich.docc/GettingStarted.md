# Getting started

Connect with an API key, call endpoints, upload and download assets.

## Overview

### Add the package

```swift
.package(url: "https://github.com/happyx94/immich-sdk-swift", from: "0.1.0"),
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

let original = try await client.downloadAsset(path: .init(id: upload.id)).ok.body.any
let data = try await Data(collecting: original, upTo: 100 << 20)
```

`uploadAsset(fileURL:isFavorite:)` reads the whole file into memory. For large videos, pass a streaming `HTTPBody` to
``Client/uploadAsset(body:filename:createdAt:modifiedAt:isFavorite:)``.

### Redirects

The API key or token goes out as a header on every request. The default transport drops `x-api-key`,
`Authorization`, `Proxy-Authorization` and `Cookie` when a redirect leaves the server's origin. If you pass your own
`URLSessionTransport`, give its session a ``CredentialStrippingRedirectDelegate`` to keep that.
