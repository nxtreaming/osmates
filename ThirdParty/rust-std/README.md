# Rust standard library

Rust's standard library, linked statically into the guest agent for each system. The build reads its version from
`rustc -vV` of the toolchain `osmates-agent/rust-toolchain.toml` pins, and takes its notice from that toolchain:
`share/doc/rust/COPYRIGHT-library.html`, which the rustc component of every toolchain carries, as text from
`textutil`.

- License: MIT OR Apache-2.0, with the Unicode tables under Unicode-3.0. `COPYRIGHT-library` lists the dependencies of
  every target's standard library; the agents' three targets link none of those for SGX or UEFI alone, such as
  `fortanix-sgx-abi` or `r-efi`.

At every Rust update, compare the sysroot's libraries of the three targets with the notice again, then set
`checkedWith.rust` to the new release.
