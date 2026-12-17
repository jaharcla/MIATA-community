# MIATA source preview — December 17, 2026

This repository includes a sanitized development snapshot of the native MIATA application, Swift core, provider routing, agent runtime, MCP components, cloud worker and tests. This is source for review and collaboration, not a signed installable release. The active development tree and HOTWIRE companion source remain separate.

## Getting started

- `Package.swift`: Swift package definition and dependency list.
- `MiataApp/` and `project.yml`: iOS app source and project definition.
- `Sources/MiataCore/`: orchestration, context, nodes, MCP and gateway.
- `Sources/MiataProvider/`: provider routing and adapters.
- `Tests/`: Swift test source; `mcp/`: Go MCP implementation; `mMCP/`: native module examples.
- `CloudBootstrap/`: experimental cloud worker.

Start with `swift test` on a compatible Swift toolchain with SQLite and zlib development libraries. For iOS, configure your own signing and build environment. This exact public snapshot has not yet been compiled or tested after sanitization. Cloud integrations may require additional setup and components not included here.

Private addresses have been removed. Set `MIATA_HEALTH_URL`, `MIATA_ORIGIN`, and `MIATA_RUNTIME_REPOSITORY` for your own deployment where applicable. Do not commit tokens, signing keys, local state or deployment credentials. Use local secure credential storage and official provider authentication.

## Contributing and licensing

Please start with issue #1 to discuss testing, architecture or collaboration. The project-wide license is not yet selected; public visibility alone does not grant a general redistribution license. Third-party MIT notices are preserved in `THIRD_PARTY_NOTICES/` for OmniRoute-derived rules and the bundled icm-architect skill. Other dependencies retain their own terms.