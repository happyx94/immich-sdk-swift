# ``Immich``

A typed Swift client for the whole Immich API.

## Overview

Immich is generated from Immich's OpenAPI spec with swift-openapi-generator and regenerated when Immich releases.
Every endpoint is an async method on ``Client``, and every response is an enum of the documented outcomes. A small
hand-written layer adds API key and token auth, Immich's millisecond dates, uploads, downloads to disk, search paging
and redirect safety. It runs on Apple platforms and Linux, and builds for Android.

```swift
import Immich

let client = Client(serverURL: URL(string: "https://photos.example.com")!, apiKey: apiKey)
let albums = try await client.getAllAlbums().ok.body.json
```

Each release matches one Immich release. ``ImmichAPI/version`` says which.

Unofficial. Not affiliated with or endorsed by the Immich project or FUTO.

## Topics

### Essentials

- <doc:GettingStarted>
- ``Client``
- ``ImmichClient``
- ``ImmichAPI``
- ``Client/UploadMissingResult``
- ``Client/UploadDryRunResult``
- ``ImmichAPI/WalkOptions``
- ``Client/DownloadOptions``
- ``Client/AssetMedia``

### Search

- ``AssetSearchPages``

### Generated API

- ``APIProtocol``
- ``Operations``
- ``Components``
- ``Servers``

### Auth and transport

- ``APIKeyMiddleware``
- ``BearerTokenMiddleware``
- ``CredentialStrippingRedirectDelegate``
- ``ImmichDateTranscoder``

### Errors

- ``ImmichError``
- ``ImmichPagingError``
- ``IncompleteDownloadError``
- ``NotModifiedError``
- ``FileChangedDuringUploadError``
- ``UploadRejectedError``
- ``NotARegularFileError``
