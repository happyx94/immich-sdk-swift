# spec

`immich-openapi-specs.json` is an unmodified copy of Immich's OpenAPI description from
[immich-app/immich](https://github.com/immich-app/immich/tree/main/open-api) at the tag in `IMMICH_VERSION`. It
belongs to the Immich project and is distributed under Immich's license (AGPL-3.0). It is kept here so changes
between Immich releases show up in diffs, and the generated code in `Sources/Immich/Generated` is built from it.

`openapi-generator-config.yaml` configures swift-openapi-generator. `scripts/regenerate.sh` refreshes the spec and the
generated code.
