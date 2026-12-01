# zmij

Victor Zverovich's C++ algorithm for printing floating-point numbers. The guest agent does not compile it: serde_json
formats numbers with the `zmij` crate, a line-by-line port of it, which every agent links. The crate's `LICENSE-MIT`
names no copyright holder, so this folder carries the original's notice for the ported code. `component.json`'s
version is the commit the crate's README names as its upstream.

- License: MIT, in `LICENSE`, the file of that commit, unchanged.

When `Cargo.lock` moves the `zmij` crate, read its README for the upstream commit, and replace `LICENSE`, the version
and the source URL if it changed. Remove this folder if the agent no longer links the crate.
