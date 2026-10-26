# LLVM compiler-rt

Compiler support code linked statically into the agents:

- the C parts of Rust's `compiler_builtins` on all three targets, and the `crtbegin.o` and `crtend.o` of the musl
  target's self-contained folder, built from Rust's LLVM;
- `libclang_rt.builtins-aarch64.a`, which llvm-mingw's clang adds to the Windows agent.

The build reads the two versions from `rustc -vV` and llvm-mingw's clang.

- License: Apache-2.0 with the LLVM exception and the legacy NCSA or MIT terms, as libunwind's. `LICENSE.TXT` is
  compiler-rt's own, from <https://github.com/llvm/llvm-project/blob/llvmorg-22.1.8/compiler-rt/LICENSE.TXT>.

At every Rust or llvm-mingw update, look at the link again (ADR-0087) and set `checkedWith` to the new versions.
