# ImmichAsyncHTTPClient

A streaming [AsyncHTTPClient](https://github.com/swift-server/async-http-client) transport for immich-sdk-swift.

On Linux and Android, `URLSessionTransport` collects the whole request before sending it and the whole response before
handing it over. That means:

- download progress runs from 0 to the end right after the transfer,
- `resumableDownload` has nothing to resume after a dropped connection,
- upload progress reaches the file size before the first byte goes out, and a large video sits in memory.

`ImmichAsyncHTTPClientTransport` streams both ways, so progress follows the network and resuming works. It runs on
Apple platforms too.

```swift
import Immich
import ImmichAsyncHTTPClient

let client = Client(
    serverURL: URL(string: "https://photos.example.com")!,
    apiKey: "...",
    transport: ImmichAsyncHTTPClientTransport()
)

try await client.resumableDownload(id: assetID, to: destination) { progress in
    print(progress.bytesReceived, progress.totalBytes ?? -1)
}
```

## Why it's a separate package

The main package keeps its dependency list short (Apple's OpenAPI runtime, URLSession transport and HTTP types).
Putting this target in the main `Package.swift` would make every app that uses only `Immich` fetch SwiftNIO,
swift-nio-ssl and the rest when SwiftPM resolves packages, even though they'd never be built. Swift Package Index and
the Android build would also have to build them. So it lives here, with its own `Package.swift`.

To use it, copy `Sources/ImmichAsyncHTTPClient/ImmichAsyncHTTPClientTransport.swift` into your app, or depend on this
directory with `.package(path:)` from a checkout. The file imports `AsyncHTTPClient`, `NIOCore`, `NIOHTTP1`,
`HTTPTypes` and `OpenAPIRuntime`, so add async-http-client, swift-nio, swift-http-types and swift-openapi-runtime to
your target's dependencies, as in this directory's `Package.swift`.

## Behaviour

- **Downloads** stream as they arrive. Progress follows the network and a dropped connection leaves the partial file
  for the next `resumableDownload` call.
- **Uploads** are read only as fast as the connection takes them, so upload progress follows the bytes sent. It runs
  ahead of what the server has read by the socket buffers, which the kernel sizes (often a few MiB on a fast link).
- **Redirects** are followed by the transport, not by AsyncHTTPClient, with the same rules as the main package's
  default transport: `Authorization`, `Proxy-Authorization`, `x-api-key` and `Cookie` are dropped when a redirect
  leaves the original origin. AsyncHTTPClient's own redirect handling keeps `x-api-key`, so a client you pass in must
  have `redirectConfiguration = .disallow`. `ImmichAsyncHTTPClientTransport.configuration()` sets that up.
  A 307 or 308 for an upload whose body can't be read twice is handed back as is.
- **Compression**: the transport doesn't decompress, so it drops any `Accept-Encoding` header and servers send plain
  bodies.
- **Timeouts**: the optional `timeout` covers getting the response headers, across redirects. Streaming the body is
  only limited by the client's read timeout, so large files work. The shared client has a 10 second connect timeout
  and a 60 second read timeout, which fires only when the connection stalls. Don't shut the shared client down.

## Tests

```sh
python3 scripts/stream_test_server.py 8093 8094 &
STREAM_TEST_SERVER=http://127.0.0.1:8093 swift test
```

`IntegrationTests` also run against a real Immich server when `IMMICH_TEST_URL` is set. They sign up an admin user,
so only use an empty server. CI runs both.
