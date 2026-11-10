#!/bin/sh
# Makes the generated loaders for AuthenticodeTests with OpenSSL and osslsigncode (brew install osslsigncode). The
# fixtures are committed, so the tests need neither. A test CA stands in for a db certificate; signed.efi is signed by a
# signer the CA issued, signed-intermediate.efi by one an intermediate issued, which its signature carries. Each loader
# is a 1 KiB PE32+ arm64 EFI application. The keys are thrown away.
#
# The *-shim-certificates.bin files are not made here: they are the certificate tables of \EFI\BOOT\BOOTAA64.EFI in
# the catalog's Debian 13, Ubuntu 26.04 and Fedora 44 cloud images (shim 16.1, 15.8-0ubuntu2 and 16.1, which each
# distribution ships and Microsoft signed), cut at the offset and size of the PE header's certificate table.
set -eu
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
python3 - "$work/unsigned.efi" <<'PY'
import struct, sys
image = bytearray(0x400)
image[0:2] = b"MZ"
struct.pack_into("<I", image, 0x3C, 0x40)
image[0x40:0x44] = b"PE\0\0"
# Machine, sections, time, symbols, symbol count, optional header size, characteristics.
struct.pack_into("<HHIIIHH", image, 0x44, 0xAA64, 1, 0, 0, 0, 240, 0x22)
optional = 0x58
struct.pack_into("<HBBIIIII", image, optional, 0x20B, 14, 0, 0x200, 0, 0, 0x1000, 0x1000)
struct.pack_into("<QIIHHHHHHIIIIHHQQQQII", image, optional + 24, 0, 0x1000, 0x200, 0, 0, 0, 0, 0, 0, 0, 0x2000,
                 0x200, 0, 10, 0, 0x100000, 0x1000, 0x100000, 0x1000, 0, 16)
section = optional + 240
image[section:section + 8] = b".text\0\0\0"
struct.pack_into("<IIIIIIHHI", image, section + 8, 0x10, 0x1000, 0x200, 0x200, 0, 0, 0, 0, 0x60000020)
# ret, then text the tests change to break the digest.
struct.pack_into("<I", image, 0x200, 0xD65F03C0)
image[0x204:0x224] = b"OSMates Authenticode test loader"
open(sys.argv[1], "wb").write(image)
PY
cat > "$work/ca.cnf" <<'CNF'
[req]
distinguished_name = name
[name]
[ca]
basicConstraints = critical, CA:true
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
[signer]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = codeSigning
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
[intermediate]
basicConstraints = critical, CA:true
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
CNF
key() { openssl genrsa -out "$work/$1.key" 2048 2> /dev/null; }
request() { openssl req -new -key "$work/$1.key" -subj "$2" -out "$work/$1.csr"; }
issue() {
    openssl x509 -req -in "$work/$1.csr" -CA "$work/$2.pem" -CAkey "$work/$2.key" -set_serial "$3" -days 3650 \
        -sha256 -extfile "$work/ca.cnf" -extensions "$4" -out "$work/$1.pem" 2> /dev/null
}
key ca
openssl req -new -x509 -key "$work/ca.key" -subj "/O=OSMates Tests/CN=OSMates Test UEFI CA" -days 3650 -sha256 \
    -config "$work/ca.cnf" -extensions ca -out "$work/ca.pem" 2> /dev/null
key signer
request signer "/O=OSMates Tests/CN=OSMates Test UEFI Signer"
issue signer ca 2 signer
key intermediate
request intermediate "/O=OSMates Tests/CN=OSMates Test Intermediate CA"
issue intermediate ca 3 intermediate
key leaf
request leaf "/O=OSMates Tests/CN=OSMates Test Intermediate Signer"
issue leaf intermediate 4 signer
openssl x509 -in "$work/ca.pem" -outform DER -out test-ca.der
cat "$work/intermediate.pem" > "$work/chain.pem"
osslsigncode sign -h sha256 -certs "$work/signer.pem" -key "$work/signer.key" -in "$work/unsigned.efi" \
    -out "$work/signed.efi" > /dev/null
osslsigncode sign -h sha256 -certs "$work/leaf.pem" -ac "$work/chain.pem" -key "$work/leaf.key" \
    -in "$work/unsigned.efi" -out "$work/signed-intermediate.efi" > /dev/null
cp "$work/unsigned.efi" "$work/signed.efi" "$work/signed-intermediate.efi" .
