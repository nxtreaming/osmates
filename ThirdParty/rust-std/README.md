# Rust standard library

Rust's standard library, linked statically into the guest agent for each system. The build reads its version from
`rustc -vV` of the toolchain `osmates-agent/rust-toolchain.toml` pins, and takes its notice from that toolchain:
`share/doc/rust/COPYRIGHT-library.html`, which the rustc component of every toolchain carries, as text from
`textutil`.

- License: MIT OR Apache-2.0, with the Unicode tables under Unicode-3.0. `COPYRIGHT-library` lists the dependencies of
  every target's standard library; the agents' three targets link none of those for SGX or UEFI alone, such as
  `fortanix-sgx-abi` or `r-efi`. It leaves out the crates of std's `backtrace` feature, which every agent links:
  addr2line 0.25.1, object 0.37.3, miniz_oxide 0.8.9 and adler2 2.0.1. Their MIT notices are carried in a folder each,
  unchanged from the published crates; miniz_oxide's `LICENSE` holds the original miniz's notice.

At every Rust update, compare the sysroot's libraries of the three targets with the notice again, compare
`lib/rustlib/src/rust/library/Cargo.lock` with it for crates it leaves out and replace those folders, then set
`checkedWith.rust` to the new release.
