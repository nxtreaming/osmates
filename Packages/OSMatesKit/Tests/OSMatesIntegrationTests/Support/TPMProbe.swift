import Foundation

// One `TPMPROBE name=value` line per fact of the guest's tpm0, `ppi` last (ADR-0105).
struct TPMProbe {
    static let script = #"""
        python3 - <<'TPMPROBE'
        import os, struct

        def say(name, value):
            with open("/dev/ttyAMA0", "w") as console:
                console.write(f"TPMPROBE {name}={value}\n")

        def read(path):
            try:
                return open(path).read().strip() or "empty"
            except OSError as error:
                return f"none-{error.errno}"

        names = {0x0004: "sha1", 0x000B: "sha256", 0x000C: "sha384", 0x000D: "sha512", 0x0012: "sm3_256"}
        tpm = "/sys/class/tpm/tpm0"
        try:
            say("driver", os.path.basename(os.readlink(f"{tpm}/device/driver")))
        except OSError as error:
            say("driver", f"none-{error.errno}")
        say("version", read(f"{tpm}/tpm_version_major"))
        try:
            say("banks", ",".join(sorted(name[4:] for name in os.listdir(tpm) if name.startswith("pcr-"))) or "none")
        except OSError as error:
            say("banks", f"none-{error.errno}")

        try:
            with open("/dev/tpmrm0", "r+b", buffering=0) as device:
                device.write(bytes.fromhex("8001 00000016 0000017A 00000005 00000000 00000001"))
                response = device.read(4096)
            code, count = struct.unpack_from(">I", response, 6)[0], struct.unpack_from(">I", response, 15)[0]
            offset, allocated = 19, []
            for _ in range(count if code == 0 else 0):
                bank, size = struct.unpack_from(">HB", response, offset)
                if any(response[offset + 3:offset + 3 + size]):
                    allocated.append(names.get(bank, hex(bank)))
                offset += 3 + size
            say("allocated", ",".join(sorted(allocated)) or f"none-{code:#x}")
        except OSError as error:
            say("allocated", f"none-{error.errno}")
        except struct.error:
            say("allocated", "none-short")

        try:
            log = open("/sys/kernel/security/tpm0/binary_bios_measurements", "rb").read(4096)
            event = log[32:32 + struct.unpack_from("<I", log, 28)[0]]
            if event[:16] == b"Spec ID Event03\0":
                count = struct.unpack_from("<I", event, 24)[0]
                digests = [struct.unpack_from("<H", event, 28 + 4 * index)[0] for index in range(count)]
                say("logged", ",".join(sorted(names.get(digest, hex(digest)) for digest in digests)))
            else:
                say("logged", "none-sha1-log")
        except OSError as error:
            say("logged", f"none-{error.errno}")
        except struct.error:
            say("logged", "none-short")

        say("pcr0", read(f"{tpm}/pcr-sha256/0"))
        say("pcr7", read(f"{tpm}/pcr-sha256/7"))
        say("ppi", read(f"{tpm}/ppi/version"))
        TPMPROBE
        """#

    let facts: [String: String]

    init(console: String) {
        facts = Dictionary(
            console.matches(of: /TPMPROBE (\w+)=(\S+)/).map { (String($0.1), String($0.2)) },
            uniquingKeysWith: { _, last in last })
    }

    subscript(_ name: String) -> String? {
        facts[name]
    }

    // The probe prints `ppi` last.
    var isComplete: Bool {
        facts["ppi"] != nil
    }

    var summary: String {
        facts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
    }

    // A PCR the firmware extended: 64 hex digits, not all zero.
    static func isMeasured(_ pcr: String?) -> Bool {
        guard let pcr, pcr.count == 64, pcr.allSatisfy(\.isHexDigit) else { return false }
        return pcr.contains { $0 != "0" }
    }
}
