# Develop OSMates

Use these pages to build OSMates, check a change and prepare a release. Start with
[Contributing](../../CONTRIBUTING.md) for issues and pull requests, and
[Architecture](../architecture.md) for the processes and module boundaries.

| Job | Page |
|---|---|
| Install tools and configure signing | [Setup](setup.md) |
| Build the app and find make targets | [Building](building.md) |
| Run unit, UI and fuzz checks, and the SDKs' and integrations' tests | [Testing](testing.md) |
| Run integration tests, prepare bases and soak a release | [Guest tests](guest-tests.md) |
| Build the Rust agents and run tests inside a guest | [Guest agent development](guest-agent.md) |
| Sign, notarize and publish a release | [Releasing](releasing.md) |
| Place code and follow API rules | [Code conventions](conventions.md) |
| Design or change a screen in the current macOS design language | [Interface conventions](conventions.md#interface-conventions) |
| Update the generated reference and decisions | [Writing docs](docs.md) |
| Find targets and folders | [Repository layout](layout.md) |
| Fix daemon registration, build mismatches and a device key the keychain asks for again | [Troubleshooting](troubleshooting.md) |

The [ADRs](../adr/README.md) explain design decisions. The [threat model](../threat-model.md) records
security boundaries and parser coverage. The [user guide](https://osmates.com/docs) explains how to use OSMates.
