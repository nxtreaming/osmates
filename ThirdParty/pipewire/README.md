# PipeWire and SPA headers

`osmates-agent-pipewire`, the PipeWire end of a Wayland screen's capture that the Linux agent carries
([ADR-0246](../../docs/adr/0246-wayland-screens-through-the-screencast-portal.md)), takes the ScreenCast portal's
stream through libpipewire's `pw_stream`. `scripts/build/build-pipewire-helper.sh` builds it against Debian trixie's
arm64 packages: `libspa-0.2-dev`, `source`, whose inline functions it compiles in, and under `packages`
`libpipewire-0.3-dev`, the headers, and `libpipewire-0.3-0t64`, whose `libpipewire-0.3.so.0` it links against. In the
guest it runs with the desktop's own libpipewire, whose interface has kept that name since PipeWire 0.3.

- Version: 1.4.2-1, from snapshot.debian.org by SHA-1, so the URLs stay.
- License: `copyright`, Debian's copyright file from `libspa-0.2-dev`'s `/usr/share/doc`, unchanged. The headers are
  under its `Expat` stanza, SPDX's MIT.

At an update, take the trixie version's three packages from <https://snapshot.debian.org/package/pipewire/>, set their
URLs (`/file/<sha1>`) and SHA-256s, the version, and `copyright` with its digest.
