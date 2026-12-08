# GNU C Library start files

`osmates-agent-pipewire`, the PipeWire end of a Wayland screen's capture that the Linux agent carries
([ADR-0246](../../docs/adr/0246-wayland-screens-through-the-screencast-portal.md)), is a glibc program, since
libpipewire is a glibc library. `scripts/build/build-pipewire-helper.sh` links it against a sysroot of Debian trixie's
arm64 packages: `libc6-dev`, `source`, whose start files `Scrt1.o`, `crti.o` and `crtn.o` are the only glibc code in
it, and `libc6`, under `packages`, whose `libc.so.6` it links against and whose copy in the guest it runs with. The
helper needs glibc 2.34 or later.

- Version: 2.41-12+deb13u5, from snapshot.debian.org by SHA-1, so the URLs stay.
- License: `copyright`, Debian's copyright file from `libc6-dev`'s `/usr/share/doc`, unchanged. The start files'
  headers grant the exceptions the expression names, which allow linking them without restriction.

At an update, take the trixie version's two packages from <https://snapshot.debian.org/package/glibc/>, set their URLs
(`/file/<sha1>`) and SHA-256s, the version, and `copyright` with its digest.
