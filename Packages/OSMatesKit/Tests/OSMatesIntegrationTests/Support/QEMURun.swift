import Foundation
import Testing

// Windows on Homebrew's QEMU, as a machine bundle's own app starts it: `-uuid` sets SMBIOS type 1, the firmware's
// variables start from Homebrew's template, and the guest may restart until it powers off (ADR-0117). It has no TPM:
// QEMU 11.1.2 under HVF refuses the virt machine's tpm-tis-device with HV_BAD_ARGUMENT (group run 10).
struct QEMURun {
    static let homebrew = URL(filePath: "/opt/homebrew", directoryHint: .isDirectory)
    static let qemu = homebrew.appending(path: "bin/qemu-system-aarch64")
    static let firmware = homebrew.appending(path: "share/qemu/edk2-aarch64-code.fd")
    static let variables = homebrew.appending(path: "share/qemu/edk2-arm-vars.fd")
    static let bound = Duration.seconds(1200)

    // What a run needs that this Mac lacks, or nil.
    static var missing: String? {
        let absent = [qemu, firmware, variables].filter { !FileManager.default.fileExists(atPath: $0.path) }
        return absent.isEmpty ? nil : "Homebrew's QEMU: \(absent.map(\.path).joined(separator: ", "))"
    }

    var disk: URL
    var uuid: UUID
    var folder: URL

    struct Ended {
        var status: Int32
        var took: Duration
        var log: String
    }

    // Starts QEMU and waits for its exit within the bound.
    func run() throws -> Ended {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let vars = folder.appending(path: "vars.fd")
        try? FileManager.default.removeItem(at: vars)
        try FileManager.default.copyItem(at: Self.variables, to: vars)
        let log = folder.appending(path: "qemu.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let logHandle = try FileHandle(forWritingTo: log)
        defer { try? logHandle.close() }

        let machine = Process()
        machine.executableURL = Self.qemu
        machine.arguments = [
            "-machine", "virt,gic-version=3", "-accel", "hvf", "-cpu", "host", "-smp", "4", "-m", "6144",
            "-drive", "if=pflash,format=raw,readonly=on,file=\(Self.firmware.path)",
            "-drive", "if=pflash,format=raw,file=\(vars.path)",
            "-drive", "if=none,id=disk,format=qcow2,file=\(disk.path)", "-device", "nvme,drive=disk,serial=import",
            "-device", "qemu-xhci", "-device", "usb-kbd", "-device", "usb-tablet", "-device", "ramfb",
            "-uuid", uuid.uuidString, "-nic", "none", "-display", "none",
        ]
        machine.standardOutput = logHandle
        machine.standardError = logHandle
        let started = ContinuousClock.now
        try machine.run()
        let deadline = DispatchWorkItem { machine.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + Double(Self.bound.components.seconds), execute: deadline)
        defer { deadline.cancel() }
        machine.waitUntilExit()
        let took = ContinuousClock.now - started
        let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        return Ended(status: machine.terminationStatus, took: took, log: text)
    }
}
