import Foundation

// The committed corpus, a folder per target in Packages/OSMatesKit/Fuzz: `seed-*` files from the targets' seeds and
// `crash-*` files of fixed findings, which are only ever added (ADR-0103).
public enum FuzzCorpus {
    public static let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Fuzz", directoryHint: .isDirectory)

    public static func folder(of name: String) -> URL {
        root.appending(path: name, directoryHint: .isDirectory)
    }

    // A folder's regular files by name, in the order a replay takes them.
    public static func inputs(in folder: URL) throws -> [(name: String, bytes: [UInt8])] {
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") }
        return try names.sorted().compactMap { name in
            let file = folder.appending(path: name)
            let values = try file.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { return nil }
            return (name, [UInt8](try Data(contentsOf: file)))
        }
    }

    public static func inputs(of name: String) throws -> [(name: String, bytes: [UInt8])] {
        try inputs(in: folder(of: name))
    }

    // Each module's FuzzTests suite and the targets in its registry, which the suite checks against this entry: a test
    // target cannot see another's registry, and a folder no suite names would run nowhere.
    public static let suites: [String: [String]] = [
        "HypervisorFuzzTests": [
            "virtqueue", "xhci", "usb-hid", "usb-serial", "usb-storage", "usb-audio", "usb-video", "usb-passthrough",
            "nvme-prp", "nvme-commands", "tpm-crb", "tpm-fifo", "virtio-pci", "virtio-net", "virtio-gpu",
            "virtio-vsock",
            "mmio", "fw-cfg", "virtio-gpu-3d", "usb-security-key", "virtio-console", "virtio-entropy",
        ],
        "FUSEFuzzTests": ["virtio-fs"],
        "TPMFuzzTests": ["tpm-commands"],
        "SecurityKeyFuzzTests": ["ctaphid", "ctap-cbor", "ctap-commands"],
        "ApplicationFuzzTests": ["console-faults", "recording-index"],
        "GuestAgentFuzzTests": ["agent-frames", "agent-replies", "capture-frames", "input-lights", "dns-queries"],
        "DomainFuzzTests": [
            "workspace-stream", "ssh-host-key", "gpt", "cast-text", "udf", "wim-image-list", "crash-summary",
            "efi-boot-check", "image-checksums", "user-data", "cast-writer", "diagnostics-text",
            "desktop-setup-console", "pairing-message", "device-message", "template-seal-console",
            "softwareupdate-listing", "variable-store-layout", "view-message", "webauthn", "powershell-stderr",
            "machine-image", "oauth-forms", "usb-descriptors", "audit-export", "image-signature", "display-layout",
        ],
        "MCPFuzzTests": ["guest-data", "mcp-messages", "mcp-http"],
        "RemoteFuzzTests": ["tailnet-http", "cloud-http"],
        "EgressFuzzTests": [
            "egress-frames", "egress-dns", "egress-tls-hello", "egress-http-requests", "egress-credential-hello",
        ],
        "CredentialProxyFuzzTests": ["credential-http-messages", "credential-websocket-frames"],
        "ImagesFuzzTests": [
            "vmdk", "expanding-disk", "machine-bundle", "qcow2", "tar", "xz", "openpgp", "authenticode",
        ],
        "PresentationFuzzTests": ["app-links"],
        "ACPFuzzTests": ["acp-messages"],
        "GPUFuzzTests": ["virtio-gpu-virgl"],
    ]

    // The folders no suite names.
    public static func orphans() throws -> [String] {
        let named = Set(suites.values.joined())
        return try FileManager.default.contentsOfDirectory(atPath: root.path).filter {
            !$0.hasPrefix(".") && !named.contains($0)
        }.sorted()
    }

    // The targets with a folder, which `make test` and `make fuzz` run.
    public static func targetCount() throws -> Int {
        try FileManager.default.contentsOfDirectory(atPath: root.path).count { name in
            var isFolder: ObjCBool = false
            return !name.hasPrefix(".")
                && FileManager.default.fileExists(atPath: root.appending(path: name).path, isDirectory: &isFolder)
                && isFolder.boolValue
        }
    }

    // Replaces the target's `seed-*` files with its seeds; `crash-*` files stay.
    public static func write(_ seeds: [FuzzSeed], of name: String, in root: URL = root) throws {
        let folder = root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for old in try FileManager.default.contentsOfDirectory(atPath: folder.path) where old.hasPrefix("seed-") {
            try FileManager.default.removeItem(at: folder.appending(path: old))
        }
        for seed in seeds {
            try Data(seed.bytes).write(to: folder.appending(path: "seed-\(seed.label)"))
        }
    }
}
