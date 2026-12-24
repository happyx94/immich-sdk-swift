# Contributing

Keep changes small and focused.

- **Bugs**: open an issue with your Immich server version, the call you made and what came back. Redact API keys,
  tokens and server URLs.
- **Generated code**: don't edit `Sources/Immich/Generated` by hand. Change `spec/openapi-generator-config.yaml` or
  `scripts/regenerate.sh`, run `./scripts/regenerate.sh` and commit the result. CI fails if the generated code
  doesn't match. Regenerate on Linux (or in the `swift:6.4` Docker image), since that's what CI compares against.
- **Pull requests**: one topic per PR, with a test (see `Tests/ImmichTests` for the stub transport). Run
  `swift build` and `swift test` first.

By contributing you agree that your contribution is licensed under the Apache License 2.0.
