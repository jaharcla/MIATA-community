# HOTWIRE installation and setup

**Development preview. No public signed installer or source package is available.**

## Requirements

A reachable MIATA gateway, a compatible HOTWIRE build and an iPhone. The current development package declares Swift 6.0 and iOS 17 or newer; this is not a verified compatibility list.

## Obtain HOTWIRE

HOTWIRE is currently a private development build. No public signed IPA, App Store release, TestFlight link or source package is available. Do not install unofficial copies. Follow the project page or volunteer for testing through the MIATA community repository. A reviewed distributable build is needed before public installation is possible.

## Set up MIATA first

Follow the MIATA installation and setup guide. Verify one provider request and ensure the gateway is reachable from the control phone over a trusted network. Keep both apps open during initial testing.

## Pair HOTWIRE (development flow)

The prototype creates a device public key and imports a MIATA-issued encrypted pairing receipt. Pair only with a gateway you control. The current development build uses a deployment-specific endpoint. A configurable endpoint and reproducible receipt provisioning are prerequisites for a verified public pairing flow.

## Verify the connection

Open HOTWIRE, use its connection flow and refresh. Confirm the gateway is reachable and the app reports a paired state. Inspect capabilities, node inventory and available agent sessions. Begin with read-only actions; sensitive operations require explicit MIATA grants.

## Troubleshooting

If disconnected, check MIATA is running, both devices have a working network path, and the build targets the intended gateway. If pairing fails, verify the receipt was generated for that device and gateway. Never share access tokens, private keys, receipts or private endpoints. Public installation remains blocked pending a reviewed distributable and portable configuration.
