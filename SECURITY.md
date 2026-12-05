# Security policy

## Report a vulnerability

Report it privately, in either of two ways:

- On GitHub, open the repository's [Security tab](https://github.com/osmates/osmates/security) and click
  **Report a vulnerability**.
- Email security@osmates.com.

Don't open a public issue, discussion or pull request about it.

A useful report has:

- the OSMates version, from OSMates > About OSMates or `osmates --version`
- whether it's the official app from osmates.com or a build from source, and its commit
- the macOS version
- the Mac model
- the steps that show the problem
- what an attacker gains, and what access they start with

We reply where you reported it. Keep the details private until the fix ships. The release notes list it under Security,
with your name if you'd like it there.

## Supported versions

We fix vulnerabilities in the latest release on each channel, and on `main`. During the beta, that's the latest beta.

## What's in scope

- the OSMates app
- `osmatesd`, the background service
- the worker, one for each running machine
- `osmates`, the command-line tool, and its MCP server, `osmates mcp`
- the guest agent inside each machine, `osmates-agent`
- `osmates-remoted`, the helper behind Remote
- the SDKs and integrations in `sdk/` and `integrations/`
- the website, osmates.com

The guest is untrusted. If code in a machine reaches your Mac beyond what OSMates gives that machine, such as the
shared folders you picked, that's a vulnerability. [`docs/threat-model.md`](docs/threat-model.md) says where untrusted
input comes in and what each process runs as.

A bug in macOS or one of Apple's frameworks goes to Apple. A bug in a component OSMates carries, such as EDK2 or
Sparkle, goes to its project. Tell us as well, so we can ship the fix.
