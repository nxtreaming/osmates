// Probe S4: live snapshots of a Linux guest that is writing to its disk, and how long save and restore take as
// the guest's memory fills up. The disk is judged by a second VM that runs e2fsck and checks every synced file.
//
// Usage: snapshot-probe linux <test guest> <work dir> <memory GiB> <fill MiB> <restart|fsync>
import AppKit
import Darwin
import Foundation
import Virtualization

setvbuf(stdout, nil, _IONBF, 0)
func say(_ text: String) { print(String(format: "[%7.2f] ", ProcessInfo.processInfo.systemUptime.truncatingRemainder(dividingBy: 10000)) + text) }
func seconds(_ duration: Duration) -> String { String(format: "%.2f s", Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18) }

let arguments = CommandLine.arguments
let guest = URL(filePath: arguments[2])
let work = URL(filePath: arguments[3])
let memoryGiB = UInt64(arguments[4]) ?? 4
let fillMiB = Int(arguments[5]) ?? 0
let snapshotMethod = arguments[6]
let disk = work.appending(path: "disk.img")
let snapshot = work.appending(path: "snapshot")

func consoleLines(_ log: URL) -> [String] {
    ((try? String(contentsOf: log, encoding: .utf8)) ?? "").replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n")
}

func lastSeq(_ log: URL) -> Int {
    consoleLines(log).compactMap { line in line.hasPrefix("OSMATES-TEST-GUEST io seq=") ? Int(line.dropFirst("OSMATES-TEST-GUEST io seq=".count)) : nil }.last ?? 0
}

func clone(_ source: URL, to destination: URL) throws {
    try? FileManager.default.removeItem(at: destination)
    guard clonefile(source.path, destination.path, 0) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
}

func fullSync(_ url: URL) throws {
    let fd = open(url.path, O_RDWR)
    guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    defer { close(fd) }
    guard fcntl(fd, F_FULLFSYNC) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
}

@MainActor final class Probe: NSObject, VZVirtualMachineDelegate {
    func configuration(disk: URL, commandLine: String, log: URL, memory: UInt64) throws -> VZVirtualMachineConfiguration {
        let c = VZVirtualMachineConfiguration()
        c.cpuCount = 2
        c.memorySize = memory << 30
        c.platform = VZGenericPlatformConfiguration()
        let boot = VZLinuxBootLoader(kernelURL: guest.appending(path: "Image"))
        boot.initialRamdiskURL = guest.appending(path: "initramfs.cpio.gz")
        boot.commandLine = "console=hvc0 " + commandLine
        c.bootLoader = boot
        let attachment = try VZDiskImageStorageDeviceAttachment(url: disk, readOnly: false, cachingMode: .automatic, synchronizationMode: .full)
        c.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: attachment)]
        if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: log)
        handle.seekToEndOfFile()
        let console = VZVirtioConsoleDeviceSerialPortConfiguration()
        console.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: handle)
        c.serialPorts = [console]
        c.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        try c.validate()
        try c.validateSaveRestoreSupport()
        return c
    }

    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {}
    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: any Error) { print("stopped with error \(error)") }

    func waitFor(_ log: URL, timeout: Double, _ condition: ([String]) -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition(consoleLines(log)) { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    /// Boots a second VM on a copy of `image` that checks the file system and the files, and returns its verdict.
    func check(_ image: URL, label: String) async throws -> String {
        let copy = work.appending(path: "check-\(label).img")
        try clone(image, to: copy)
        let log = work.appending(path: "check-\(label).log")
        try? FileManager.default.removeItem(at: log)
        let vm = VZVirtualMachine(configuration: try configuration(disk: copy, commandLine: "osmates.disk=check", log: log, memory: 1))
        try await vm.start()
        _ = await waitFor(log, timeout: 120) { $0.contains { $0.hasPrefix("OSMATES-TEST-GUEST check") } }
        try? await vm.stop()
        let lines = consoleLines(log)
        let notes = lines.filter { $0.contains("e2fsck:") && ($0.contains("recover") || $0.contains("FIXED") || $0.contains("ERROR") || $0.contains("clean") || $0.contains("files")) }
            .map { $0.replacingOccurrences(of: "OSMATES-TEST-GUEST e2fsck: ", with: "") }
        let verdict = lines.last { $0.hasPrefix("OSMATES-TEST-GUEST check") }?.replacingOccurrences(of: "OSMATES-TEST-GUEST ", with: "") ?? "no verdict"
        try? FileManager.default.removeItem(at: copy)
        return "\(verdict) | \(notes.joined(separator: " / "))"
    }

    func run() async throws {
        try? FileManager.default.removeItem(at: work)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: disk.path, contents: nil)
        try FileHandle(forWritingTo: disk).truncate(atOffset: 4 << 30)
        let log = work.appending(path: "console.log")
        let commandLine = "osmates.disk=format osmates.load=io" + (fillMiB > 0 ? " osmates.fill=\(fillMiB)" : "")
        let configuration = try configuration(disk: disk, commandLine: commandLine, log: log, memory: memoryGiB)
        var vm = VZVirtualMachine(configuration: configuration)
        vm.delegate = self
        try await vm.start()
        let filled = await waitFor(log, timeout: 300) { lines in (fillMiB == 0 || lines.contains { $0.hasPrefix("OSMATES-TEST-GUEST filled=") }) }
        guard filled, await waitFor(log, timeout: 120, { _ in lastSeq(log) >= 15 }) else { say("guest not ready"); exit(3) }
        say("guest has \(memoryGiB) GiB, \(fillMiB) MiB of it filled with random data; load at seq \(lastSeq(log))")

        // Take a live snapshot while the load runs.
        var clock = ContinuousClock.now
        try await vm.pause()
        let paused = ContinuousClock.now - clock
        let seqAtSnapshot = lastSeq(log)
        clock = ContinuousClock.now
        let state = snapshot.appending(path: "state.vzvmsave")
        try await vm.saveMachineStateTo(url: state)
        let saved = ContinuousClock.now - clock
        var stopped = Duration.zero, restored = Duration.zero, synced = Duration.zero
        if snapshotMethod == "restart" {
            clock = ContinuousClock.now
            try await vm.stop()
            stopped = ContinuousClock.now - clock
        } else {
            clock = ContinuousClock.now
            try fullSync(disk)
            synced = ContinuousClock.now - clock
        }
        clock = ContinuousClock.now
        try clone(disk, to: snapshot.appending(path: "disk.img"))
        let cloned = ContinuousClock.now - clock
        clock = ContinuousClock.now
        if snapshotMethod == "restart" {
            vm = VZVirtualMachine(configuration: configuration)
            vm.delegate = self
            try await vm.restoreMachineStateFrom(url: state)
            restored = ContinuousClock.now - clock
            clock = ContinuousClock.now
        }
        try await vm.resume()
        let resumed = ContinuousClock.now - clock
        let stateSize = ((try? FileManager.default.attributesOfItem(atPath: state.path)[.size]) as? Int ?? 0) >> 20
        say("SNAPSHOT (\(snapshotMethod)) pause \(seconds(paused)), save \(seconds(saved)) (\(stateSize) MiB), stop \(seconds(stopped)), fsync \(seconds(synced)), clone \(seconds(cloned)), restore \(seconds(restored)), resume \(seconds(resumed)); seq at snapshot \(seqAtSnapshot)")
        let afterResume = await waitFor(log, timeout: 30) { _ in lastSeq(log) > seqAtSnapshot + 5 }
        say("guest kept writing after the snapshot: \(afterResume), seq \(lastSeq(log))")

        // A crash-consistent copy taken while the guest writes, for comparison.
        try clone(disk, to: work.appending(path: "running-copy.img"))
        let seqAtRunningCopy = lastSeq(log)
        try await Task.sleep(for: .seconds(5))

        // Revert to the snapshot: memory and disk together.
        clock = ContinuousClock.now
        try await vm.stop()
        try clone(snapshot.appending(path: "disk.img"), to: disk)
        vm = VZVirtualMachine(configuration: configuration)
        vm.delegate = self
        try await vm.restoreMachineStateFrom(url: state)
        try await vm.resume()
        let reverted = ContinuousClock.now - clock
        let before = lastSeq(log)
        let resumedWriting = await waitFor(log, timeout: 30) { lines in lines.suffix(40).contains("OSMATES-TEST-GUEST io seq=\(seqAtSnapshot + 2)") }
        say("REVERT in \(seconds(reverted)); console was at seq \(before); guest wrote seq \(seqAtSnapshot + 2) again after the revert: \(resumedWriting)")
        try await Task.sleep(for: .seconds(5))
        try await vm.stop()

        say("CHECK snapshot disk (seq at snapshot \(seqAtSnapshot)): \(try await check(snapshot.appending(path: "disk.img"), label: "snapshot"))")
        say("CHECK disk after revert and more writes, then a hard stop: \(try await check(disk, label: "reverted"))")
        say("CHECK copy taken while writing (seq \(seqAtRunningCopy)): \(try await check(work.appending(path: "running-copy.img"), label: "running"))")
        exit(0)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
Task { @MainActor in
    do { try await Probe().run() } catch { say("failed: \(error)"); exit(2) }
}
app.run()
