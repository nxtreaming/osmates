# musl

The C library of the Linux agent: Rust's `aarch64-unknown-linux-musl` target links its `libc.a` and the `crt1.o`,
`crti.o` and `crtn.o` its self-contained folder carries, statically.

OSMates links one file of it as well: `src/crypt/crypt_sha512.c`, carried unchanged in
`Packages/OSMatesCore/Sources/CMuslCrypt`, writes the SHA-512-crypt hashes of an installer's accounts (ADR-0156)
and of the password a person gives a Linux account (ADR-0215).

- Version: 1.2.5, which Rust's musl targets ship from 1.93 on.
- License: MIT, in `COPYRIGHT`, the release's own, unchanged, from
  <https://git.musl-libc.org/cgit/musl/plain/COPYRIGHT?h=v1.2.5>.

At every Rust update, check which musl the target ships, then set `checkedWith.rust` to the new release.
At a musl update, copy `src/crypt/crypt_sha512.c` from the release's tarball and set its SHA-256 in `carried`.
