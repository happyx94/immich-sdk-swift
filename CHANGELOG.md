# Changelog

## 0.1.0

First release, generated from Immich v4.0.1.

- Typed client for the whole Immich API, generated with swift-openapi-generator 1.14.4.
- `Client(serverURL:apiKey:)` and `Client(serverURL:accessToken:)`.
- `ImmichDateTranscoder` for Immich's millisecond timestamps.
- `uploadAsset(data:filename:createdAt:...)` and `uploadAsset(fileURL:)`.
