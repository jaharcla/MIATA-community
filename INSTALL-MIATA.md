# MIATA installation and setup

**Development preview. No signed public installer is available.**

## Requirements

Git, a Mac with Xcode and Swift 5.9 or newer for iOS builds, your own Apple signing identity and an iPhone. The source declares iOS 15 as its minimum target; this is not a tested compatibility guarantee. No jailbreak is needed.

## Get the source and test the core

Clone the public source preview:

```sh
git clone https://github.com/jaharcla/MIATA-community.git
cd MIATA-community
swift test
```

On Linux, install SQLite and zlib development libraries first (libsqlite3-dev and zlib1g-dev on Debian/Ubuntu). The sanitized public snapshot has not yet been validated on a clean machine.

## Build for iPhone (experimental)

The repository includes MiataApp, Package.swift and an XcodeGen project.yml. If using XcodeGen, install it, replace developer-specific bundle identifiers with your own, run xcodegen generate, open the generated project in Xcode, select your signing team and physical device, then build and run. Enable Developer Mode if prompted. Dependency and signing adjustments may be necessary; this build path is not yet verified.

## Configure your gateway

Open Provider configuration, enter your provider base URL and model, authenticate using a supported flow or your own key, then save provider settings. For OmniRoute migration, import your own supported export, review validated accounts and apply them. Configure trusted MCP servers or the MCP bridge separately. Desktop stdio processes do not automatically run on iOS.

## Connect and verify

In Server, inspect the listener address and access token. Keep MIATA open. From a trusted client on a reachable network, configure the displayed base URL and token, list available models and send a short test request. Then verify a read-only MCP tool. Do not expose an unauthenticated listener or share credentials.

## Troubleshooting and limitations

If the build fails, record your Xcode and Swift versions and first compiler error. If a client cannot connect, confirm MIATA is open, its listener is active, the network path works and the credentials are valid. Cloud integrations may need additional services or OAuth registration. iOS suspension can interrupt hosting. No signed public IPA, App Store release or TestFlight release is confirmed.

## Native agent execution and recovery

The native agent loop runs locally as an on-device scheduler and persists run state,
worker identity, variables, operation receipts and verification evidence in the
SQLite-backed agent store. A run can be restored after interruption, but execution
is not replayed silently: dispatched operations become failed or uncertain and
require reconciliation before dependent work continues.

Tool calls are dispatched only to registered, policy-approved destinations. A
missing or stale node capability produces a named blocker, while successful and
uncertain operations remain distinguishable in the run ledger. Retries and review
attempts are bounded, and completion requires resolved work plus any required
workspace tests, independent audit or reviewer evidence.

This is a development preview. It does not provision Codespaces, Colab, Kaggle or
other external infrastructure, and it does not claim a cloud result as complete
when an operation was interrupted or its receipt cannot be verified. External
integrations still require the configured accounts, OAuth registrations, grants
and services described for each provider.
