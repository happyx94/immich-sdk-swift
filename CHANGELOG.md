# Changelog

## Unreleased

- DocC catalog with a getting started article, for the hosted docs on Swift Package Index.

## 0.1.0

First release, generated from Immich v4.0.1.

- Typed client for the whole Immich API, generated with swift-openapi-generator 1.14.4.
- `Client(serverURL:apiKey:)`, `Client(serverURL:accessToken:)` and `Client(serverURL:)`; `ImmichClient` alias.
- `ImmichDateTranscoder` for Immich's millisecond timestamps.
- `uploadAsset(data:...)`, `uploadAsset(body:...)` for streaming, and `uploadAsset(fileURL:)`.
