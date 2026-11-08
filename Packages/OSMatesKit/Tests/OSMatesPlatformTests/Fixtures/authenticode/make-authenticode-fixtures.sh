#!/bin/sh
# Makes the fixtures of WindowsAgentSignatureTests: a small PE32+ for Windows on Arm that llvm-mingw links
# (scripts/build/fetch-llvm-mingw.sh), and the same file signed once by osslsigncode (brew install osslsigncode) with a
# certificate made here and thrown away. The fixtures are committed, so the tests need neither tool.
set -eu
cd "$(dirname "$0")"
ROOT="$(cd ../../../../../.. && pwd)"
trap 'rm -f tiny.c key.pem cert.pem' EXIT
"$ROOT/scripts/build/fetch-llvm-mingw.sh" "$ROOT/.build/llvm-mingw"
printf 'void start(void) {}\n' >tiny.c
"$ROOT/.build/llvm-mingw/bin/aarch64-w64-mingw32-clang" -nostdlib -Wl,-e,start -Wl,--no-insert-timestamp \
    -o tiny.exe tiny.c
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=OSMates test fixture' -keyout key.pem -out cert.pem \
    2>/dev/null
rm -f tiny-signed.exe
osslsigncode sign -certs cert.pem -key key.pem -h sha256 -in tiny.exe -out tiny-signed.exe
