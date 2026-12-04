import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesImages
import Testing

// Machines on OSMates' own engine (ADR-0018), which boots EDK2 from Debian's archive.
extension IntegrationEnvironment {
    // osmatesd's folder of egress logs, where `vm logs --source egress` finds a machine's by its identifier.
    static let egressFolder = URL.applicationSupportDirectory.appending(
        path: "OSMates/Egress", directoryHint: .isDirectory)

    // A spec file in a folder of its own, with a copy of the firmware's variable store; `suspension` is where a suspend
    // saves it (ADR-0064). An `egress` policy logs to osmatesd's folder, as a library machine's does (ADR-0086).
    func makeFirmwareMachine(
        named name: String, firmware package: FirmwarePackage = .edk2,
        disks: [DiskSpec] = [], discDrives: [DiscDrive]? = nil, network: NetworkAttachment? = nil,
        display: DisplaySpec? = nil, tpm: Bool = false,
        shares: [SharedFolder] = [], cpuCount: Int = 2, memorySize: UInt64 = 1 << 30, directory: URL? = nil,
        suspension: URL? = nil, processor: ProcessorModel = .standard, sound: SoundSettings? = nil,
        egress: EgressPolicy? = nil, id: VirtualMachineID = VirtualMachineID()
    ) async throws -> (VirtualMachineSpec, URL) {
        let firmware = try await ImageCache(unpacker: .inThisProcess).firmware(package)
        let work =
            directory
            ?? workDirectory.appending(
                path: "\(name)-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let variables = work.appending(path: "variables.fd")
        try FileManager.default.copyItem(at: firmware.variables, to: variables)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: variables.path)
        let spec = VirtualMachineSpec(
            id: id, name: name, cpuCount: cpuCount, memorySize: memorySize,
            boot: .firmware(
                FirmwareBoot(
                    code: firmware.code, variables: variables,
                    tpmState: tpm ? work.appending(path: "tpm", directoryHint: .isDirectory) : nil,
                    processor: processor)),
            disks: disks, discDrives: discDrives, network: network,
            display: display, serialConsoleLog: work.appending(path: "serial.log"), suspension: suspension,
            shares: shares, sound: sound, egress: egress,
            egressLog: egress.map { _ in EgressLogs.file(of: id, in: Self.egressFolder) })
        try JSONEncoder().encode(spec).write(to: work.appending(path: "spec.json"))
        return (spec, work)
    }

    // A copy of a cloud image, started, in which cloud-init runs `script` as a service at the first boot, with
    // `seedFiles` on the seed disc beside cloud-init's; returns the files to remove afterwards.
    func startEngineLinux(
        named name: String, image id: String = "ubuntu-26.04", firmware: FirmwarePackage = .edk2,
        tpm: Bool = false, display: DisplaySpec? = nil, running script: String, network: NetworkAttachment?,
        shares: [SharedFolder] = [], cpuCount: Int = 2, memorySize: UInt64 = 1 << 30, files: URL? = nil,
        dataDisks: [DiskSpec] = [], discDrives: [DiscDrive]? = nil, suspension: URL? = nil,
        processor: ProcessorModel = .standard,
        seedFiles: [URL] = [], sound: SoundSettings? = nil, egress: EgressPolicy? = nil,
        machine: VirtualMachineID = VirtualMachineID(), displayCount: Int? = nil, camera: CameraSettings? = nil,
        prepare: () throws -> [URL] = { [] }
    ) async throws -> (VirtualMachineSpec, [URL]) {
        let image = try #require(GuestImage.catalog.first { $0.id == id })
        let base = try await ImageCache(unpacker: .inThisProcess).baseImage(of: image, limit: .max) { _ in }
        let unique = "\(name)-\(UUID().uuidString.prefix(8))"
        let disk = workDirectory.appending(path: "\(unique).img")
        let seed = workDirectory.appending(path: "\(unique)-seed", directoryHint: .isDirectory)
        let disc = seed.appendingPathExtension("iso")
        try FileManager.default.copyItem(at: base.url, to: disk)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: disk.path)
        try FileManager.default.createDirectory(at: seed, withIntermediateDirectories: true)
        let content = ("#!/bin/sh\n" + script).split(separator: "\n", omittingEmptySubsequences: false)
            .map { "      " + $0 }.joined(separator: "\n")
        let userData = """
            #cloud-config
            write_files:
              - path: /usr/local/bin/osmates-probe
                permissions: '0755'
                content: |
            \(content)
            runcmd:
              - [ systemd-run, --unit, osmates-probe, /usr/local/bin/osmates-probe ]

            """
        try Data(userData.utf8).write(to: seed.appending(path: "user-data"))
        try Data("instance-id: \(unique)\nlocal-hostname: network\n".utf8).write(
            to: seed.appending(path: "meta-data"))
        for file in seedFiles {
            try FileManager.default.copyItem(at: file, to: seed.appending(path: file.lastPathComponent))
        }
        try run(
            URL(filePath: "/usr/bin/hdiutil"), "makehybrid", "-quiet", "-ov", "-iso", "-joliet",
            "-default-volume-name", "cidata", "-o", disc.path, seed.path)
        let made = try await makeFirmwareMachine(
            named: name, firmware: firmware,
            disks: [DiskSpec(image: disk)] + dataDisks + [DiskSpec(image: disc, readOnly: true)],
            discDrives: discDrives, network: network,
            display: display, tpm: tpm, shares: shares, cpuCount: cpuCount, memorySize: memorySize, directory: files,
            suspension: suspension, processor: processor, sound: sound, egress: egress, id: machine)
        var spec = made.0
        let work = made.1
        if let displayCount {
            spec.displayCount = displayCount
            try JSONEncoder().encode(spec).write(to: work.appending(path: "spec.json"))
        }
        if let camera {
            spec.camera = camera
            try JSONEncoder().encode(spec).write(to: work.appending(path: "spec.json"))
        }
        let prepared = try prepare()
        try run(cli, "vm", "start", work.appending(path: "spec.json").path)
        return (spec, [disk, seed, disc, work] + prepared)
    }
}

// The same agent checks run on both engines (ADR-0187). Desktops run on the OSMates engine unless
// OSMATES_LINUX_DESKTOP_ENGINE=virtualization puts their rows on Apple Virtualization (ADR-0223).
extension IntegrationEnvironment {
    static var linuxEngineArguments: [String] {
        ProcessInfo.processInfo.environment["OSMATES_LINUX_ENGINE"].map { ["--engine", $0] } ?? []
    }

    static var linuxDesktopEngine: VirtualMachineEngineKind {
        ProcessInfo.processInfo.environment["OSMATES_LINUX_DESKTOP_ENGINE"].flatMap(VirtualMachineEngineKind.init)
            ?? .hypervisor
    }

    static var linuxDesktopEngineArguments: [String] {
        ["--engine", linuxDesktopEngine.rawValue]
    }
}
