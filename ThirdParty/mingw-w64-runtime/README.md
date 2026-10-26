# mingw-w64 runtime

The C runtime of the Windows agent: llvm-mingw links its `crt2.o`, `crtbegin.o`, `crtend.o`, `libmingw32.a`,
`libmingwex.a` and the import libraries of Windows' DLLs statically. llvm-mingw builds it from a mingw-w64 commit that
no release tags, the one its `build-mingw-w64.sh` names, so the version in `component.json` is that commit; the
headers' version numbers are the next release's, not one that exists.

- License: `COPYING.MinGW-w64-runtime.txt`, the runtime's notice for a program linked statically against it, unchanged,
  from that commit. The expression is `LicenseRef-mingw-w64-runtime` with the whole file as its text.
- The notice's headers and IDLs taken from Wine are LGPL-2.1-or-later. None reaches the agent: it compiles no C, as
  `Cargo.lock` has no `cc` or `cmake` crate, which `ComponentManifestTests` checks, and it imports Windows through
  `windows-link`'s `raw-dylib`, so no library built from an IDL, such as `libuuid.a`, is linked. Its version resource
  takes constants from `winver.h`, which with the headers it includes is in the public domain
  ([ADR-0089](../../docs/adr/0089-the-windows-agent-carries-a-version-resource-and-ships-unsigned.md)).

At every llvm-mingw update, set `version` and the source URL to the mingw-w64 commit its `build-mingw-w64.sh` names,
take the file from that commit, look at the link again (ADR-0087) and set `checkedWith` to the new version.
