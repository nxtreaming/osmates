# LLVM libunwind

The unwinder of the Linux and Windows agents, linked statically: the `libunwind.a` of Rust's musl target, built from
Rust's LLVM, and llvm-mingw's, which the static C runtime of the Windows agent takes. The build reads the two versions
from `rustc -vV` and llvm-mingw's clang, so the document has a package for each.

- License: Apache-2.0 with the LLVM exception, which waives attribution for what a compiler embeds, and the legacy
  NCSA or MIT terms of code from before the relicensing, which ask for the notice. `LICENSE.TXT` is libunwind's own,
  the same in LLVM 22.1.8 and 23.1.2, from <https://github.com/llvm/llvm-project/blob/llvmorg-22.1.8/libunwind/LICENSE.TXT>.

At every Rust or llvm-mingw update, compare the file and set `checkedWith` to the new versions.
