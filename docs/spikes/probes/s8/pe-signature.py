import sys, struct
path, prefix = sys.argv[1], sys.argv[2]
b = open(path, "rb").read()
pe = struct.unpack_from("<I", b, 0x3C)[0]
assert b[pe:pe + 4] == b"PE\0\0"
machine = struct.unpack_from("<H", b, pe + 4)[0]
opt = pe + 24
magic = struct.unpack_from("<H", b, opt)[0]
dd = opt + (112 if magic == 0x20B else 96)
# Data directory 4 is the certificate table, and its address is a file offset, not an RVA.
off, size = struct.unpack_from("<II", b, dd + 4 * 8)
print(f"machine 0x{machine:04x} certtable off {off} size {size}")
p, n = off, 0
while p < off + size:
    length, rev, typ = struct.unpack_from("<IHH", b, p)
    blob = b[p + 8:p + length]
    open(f"{prefix}.{n}.p7", "wb").write(blob)
    print(f"cert {n}: rev 0x{rev:x} type {typ} len {length}")
    n += 1
    p += (length + 7) & ~7
