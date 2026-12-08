import Darwin
import Foundation
import OSMatesDomain
import OSMatesProcess
import Synchronization

// Attaching the image, as `diskutil image info` does, would have the kernel read its untrusted partition table.
enum ASIFImage {
    static let diskutil = URL(filePath: "/usr/sbin/diskutil")

    // An image read through a descriptor: diskutil reads only a path, so it is copied to `copy` first, beside the RAW
    // it becomes, and the copy goes once converted or not (ADR-0090 point 6, ADR-0147 point 4).
    static func convert(
        from input: ImageInput, copy: URL, to disk: URL, diskutil: URL = diskutil, limit: UInt64? = nil,
        stop: StopSignal?
    ) throws {
        defer { try? FileManager.default.removeItem(at: copy) }
        try SparseFileWriter(creating: copy, stop: stop, limit: limit).copy(
            from: input, short: DiskImageProblem.truncated)
        try convert(copy, to: disk, diskutil: diskutil, stop: stop)
    }

    static func convert(_ source: URL, to disk: URL, diskutil: URL = diskutil, stop: StopSignal?) throws {
        // With standard input empty, an encrypted image fails instead of asking for its passphrase.
        let arguments = ["image", "--stdinpassphrase", "create", "from", "--format", "RAW", source.path, disk.path]
        do {
            try RunningTool.run(diskutil, arguments, stop: stop)
        } catch let failure as ToolFailure {
            throw ImageError.unpackerFailed("The ASIF image could not be converted: \(failure)")
        }
        var info = stat()
        guard stat(disk.path, &info) == 0 else {
            throw ImageError.unpackerFailed("diskutil wrote no disk: \(String(cString: strerror(errno)))")
        }
        let size = UInt64(max(info.st_size, 0))
        guard size <= SparseFileWriter.largestDisk else { throw ImageError.unsupportedImage(.tooLarge(size)) }
        guard size % 512 == 0, size > 0 else { throw ImageError.unsupportedImage(.rawSize(size)) }
        try SparseFileWriter.sparsify(disk, stop: stop)
    }
}

// The system tool the unpacker runs now, which a SIGTERM to the unpacker ends first, and a raised stop ends.
enum RunningTool {
    private static let current = Mutex<Process?>(nil)

    static func terminate() {
        current.withLock { process in
            if process?.isRunning == true { process?.terminate() }
        }
    }

    // Both pipes are read while it runs, so that neither fills; one that does not exit with 0 throws a ToolFailure
    // with what it said on standard error.
    static func run(_ tool: URL, _ arguments: [String], stop: StopSignal?) throws {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        do {
            try current.withLock { running in
                try process.run()
                running = process
            }
        } catch {
            throw ToolFailure(
                command: ToolFailure.command(tool, arguments), end: .notStarted(error.localizedDescription))
        }
        defer { current.withLock { $0 = nil } }
        let said = Collected()
        let read = DispatchGroup()
        for (pipe, keeps) in [(output, false), (errors, true)] {
            read.enter()
            Thread {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                if keeps { said.set(data) }
                read.leave()
            }.start()
        }
        var stopped = false
        while ended.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
            if stop?.isRaised == true, !stopped {
                stopped = true
                process.terminate()
            }
        }
        read.wait()
        if stopped || stop?.isRaised == true { throw CancellationError() }
        let status = process.terminationStatus
        let signalled = process.terminationReason == .uncaughtSignal
        guard status == 0, !signalled else {
            throw ToolFailure(
                command: ToolFailure.command(tool, arguments), end: signalled ? .signalled(status) : .exited(status),
                said: ToolFailure.said(errors: said.data, output: nil))
        }
    }

    private final class Collected: Sendable {
        private let state = Mutex(Data())

        var data: Data { state.withLock { $0 } }

        func set(_ data: Data) {
            state.withLock { $0 = data }
        }
    }
}
