// Probe P1: boot a vendor arm64 cloud image (raw, UEFI) with VZEFIBootLoader and a cloud-init NoCloud seed, and
// report what the guest writes to its virtio console.
//
// Usage: efi-cloud-image <disk.img> <seed.iso> <work dir> [seconds]
import Foundation
import Virtualization

setvbuf(stdout, nil, _IONBF, 0)
let arguments = CommandLine.arguments
let disk = URL(filePath: arguments[1])
let seed = URL(filePath: arguments[2])
let work = URL(filePath: arguments[3])
let limit = Double(arguments.count > 4 ? arguments[4] : "300") ?? 300
let console = work.appending(path: "console.log")
let started = Date()

func say(_ text: String) { print(String(format: "[%6.1f] ", Date().timeIntervalSince(started)) + text) }

@MainActor final class Probe: NSObject, VZVirtualMachineDelegate {
    var vm: VZVirtualMachine!

    func configuration() throws -> VZVirtualMachineConfiguration {
        let platform = VZGenericPlatformConfiguration()
        let identifierFile = work.appending(path: "machine-identifier.bin")
        if let data = try? Data(contentsOf: identifierFile), let identifier = VZGenericMachineIdentifier(dataRepresentation: data) {
            platform.machineIdentifier = identifier
        } else {
            try platform.machineIdentifier.dataRepresentation.write(to: identifierFile)
        }
        let storeFile = work.appending(path: "efi-variables.bin")
        let store = FileManager.default.fileExists(atPath: storeFile.path)
            ? VZEFIVariableStore(url: storeFile)
            : try VZEFIVariableStore(creatingVariableStoreAt: storeFile)
        let boot = VZEFIBootLoader()
        boot.variableStore = store

        let c = VZVirtualMachineConfiguration()
        c.platform = platform
        c.bootLoader = boot
        c.cpuCount = 4
        c.memorySize = 4 << 30
        let root = try VZDiskImageStorageDeviceAttachment(
            url: disk, readOnly: false, cachingMode: .automatic, synchronizationMode: .full)
        let seedAttachment = try VZDiskImageStorageDeviceAttachment(url: seed, readOnly: true)
        c.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: root), VZVirtioBlockDeviceConfiguration(attachment: seedAttachment)]
        let network = VZVirtioNetworkDeviceConfiguration()
        network.attachment = VZNATNetworkDeviceAttachment()
        c.networkDevices = [network]
        FileManager.default.createFile(atPath: console.path, contents: nil)
        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        serial.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: nil, fileHandleForWriting: try FileHandle(forWritingTo: console))
        c.serialPorts = [serial]
        c.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        c.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]
        try c.validate()
        return c
    }

    func run() async throws {
        vm = VZVirtualMachine(configuration: try configuration())
        vm.delegate = self
        try await vm.start()
        say("started")
        var reported = 0
        while Date().timeIntervalSince(started) < limit {
            try await Task.sleep(for: .seconds(1))
            let lines = ((try? String(contentsOf: console, encoding: .utf8)) ?? "")
                .replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n")
                .filter { $0.contains("OSMATES-PROBE") || $0.contains("Cloud-init") || $0.contains("cloud-init") }
            for line in lines.dropFirst(reported) { say("console: \(line.prefix(200))") }
            reported = max(reported, lines.count)
            if lines.contains(where: { $0.contains("OSMATES-PROBE done") }) { break }
        }
        say("stopping")
        try? vm.requestStop()
        try await Task.sleep(for: .seconds(20))
        if vm.state != .stopped { try await vm.stop() }
        exit(0)
    }

    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        print("guest stopped")
        exit(0)
    }

    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: any Error) {
        print("stopped with error \(error)")
        exit(1)
    }
}

Task { @MainActor in
    do { try await Probe().run() } catch {
        print("error: \(error)")
        exit(1)
    }
}
RunLoop.main.run()
