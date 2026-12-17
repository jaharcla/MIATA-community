# MIATA

**Turn an unused iPhone into an AI infrastructure node.**

I started MIATA because I use OmniRoute, MCPProxy and other AI development tools every day, but my development laptop has limited resources. I couldn't justify buying a second computer or a server, and I already had an old iPhone 11 Pro.

MIATA is a native Swift/iOS project exploring how to move AI infrastructure off the development machine and onto hardware you already own, without jailbreaking or system tweaks.

## Installation and setup

- [MIATA source build and setup](INSTALL-MIATA.md)
- [HOTWIRE companion setup and release status](INSTALL-HOTWIRE.md)

## Development progress

The current prototype includes:

- Native inference-provider routing, with requests from external applications through the iPhone.
- MCP hosting and tunnelling.
- A dedicated agent harness.
- Authenticated integrations with Google Colab, Kaggle and GitHub Codespaces, and local workspace access.
- Remote Windows tooling and desktop capture integration.
- HOTWIRE, a companion iOS app for managing MIATA, agents and connected nodes.

These are development-stage integrations, not a claim that every workflow is production-ready.

## The bigger idea

The iPhone acts as a control and orchestration node. It doesn't have to run large language models locally: it can coordinate tools, providers, agent state and execution on other machines.

I'm working toward heterogeneous nodes (old phones, laptops, Raspberry Pis and cloud runtimes), capability-aware delegation, persistent context trees and reliable task recovery. These are roadmap goals; distributed scheduling and unattended reliability still need validation.

## Get involved

I'm looking for developers and testers interested in:

- Swift and iOS networking, lifecycle constraints, and resource profiling.
- MCP interoperability and provider routing.
- Agent harness reliability, context persistence and recovery.
- Distributed systems and cloud workspace integrations.
- Testing on older iPhones and low-resource devices.

Open an issue to introduce yourself, suggest an integration, discuss the architecture or volunteer to test. Please do not post credentials or private endpoints.

This is the public community and development-update repository. A sanitized native MIATA source preview is now available in this repository. See [source release notes](SOURCE-RELEASE.md) for configuration, limitations and licensing status. No signed public build is available yet.

Built by [jaharcla](https://github.com/jaharcla).

## HOTWIRE companion app

Browse the [public HOTWIRE native iOS source preview](https://github.com/jaharcla/HOTWIRE-community). HOTWIRE manages MIATA from your main phone. Both repositories are development snapshots; see their configuration and licensing notes.
