# LLVM

The libraries of LLVM 15 that [DXMT](../dxmt/README.md)'s shader converter, airconv, links to turn Direct3D shaders
into Metal's: the IR, its passes, the bitcode writer and what they need. DXMT takes LLVM 15 and no other major version.
`scripts/build/build-dxmt.sh` downloads the release's source archive, checks its SHA-256 and builds, with CMake and
Ninja, only the libraries DXMT's `src/airconv/meson.build` names, for arm64 and macOS 26.4, with no target, tool,
zstd, zlib, libxml2 or terminfo. It installs them and LLVM's headers into `.build/dxmt/llvm` and keeps them there while
the pin, the libraries and the options stay. They are linked statically into `libdxmt-native.dylib`; nothing else of
OSMates links them.

- Version: 15.0.7, the last release of LLVM 15, from
  <https://github.com/llvm/llvm-project/releases/tag/llvmorg-15.0.7>. The archive's signature, `.sig` beside it, is
  the release manager's.
- License: Apache-2.0 with the LLVM exception, and the legacy NCSA terms of code from before the relicensing, in
  `LICENSE.TXT`, `llvm/LICENSE.TXT` unchanged. The exception waives attribution only for what a compiler embeds, so
  the libraries need their notices. Three files of `lib/Support` that the library takes carry other terms in their
  header comments, which LLVM ships in no separate file: `LICENSE-regex` is lines 1 to 36 of `regcomp.c`, BSD-3-Clause,
  `LICENSE-strlcpy` lines 1 to 17 of `regstrlcpy.c`, ISC, and `LICENSE-ConvertUTF` lines 8 to 28 of `ConvertUTF.cpp`,
  Unicode, Inc.'s terms, which ask that the notice stay attached and have no SPDX identifier, so the manifest names
  them `LicenseRef-Unicode-ConvertUTF`. `MD5.cpp` and `SHA1.cpp` are in the public domain. Which files these are comes
  from the symbols `libdxmt-native.dylib` defines (`nm -U`): xxHash, BLAKE3 and the Unicode name tables are not in it.

A newer DXMT that names other libraries rebuilds them by itself. To take another LLVM release, which DXMT has to accept
first, change `version`, `source.url` and `source.sha256` (`curl -fsSL <url> | shasum -a 256`), compare the four
notice files with the release's source and the defined symbols with the list above, and run `make dxmt`.
