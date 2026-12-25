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
        let writer = try SparseFileWriter(creating: copy, stop: stop, limit: limit)
        try writer.copy(from: input, short: DiskImageProblem.truncated)
        try convert(copy, of: writer.written, to: disk, diskutil: diskutil, limit: limit, stop: stop)
    }

    // An ASIF's table can name one block many times, so its RAW may take far more than its file: diskutil ends once
    // the two, the source with its `taken` bytes, take more than `limit`.
    static func convert(
        _ source: URL, of taken: UInt64 = 0, to disk: URL, diskutil: URL = diskutil, limit: UInt64? = nil,
        stop: StopSignal?
    ) throws {
        func checkRoom() throws {
            var info = stat()
            guard let limit, stat(disk.path, &info) == 0 else { return }
            let needed = taken + UInt64(max(info.st_blocks, 0)) * 512
            guard needed <= limit else { throw ImageError.roomExceeded(needed: needed, available: limit) }
        }
        // With standard input empty, an encrypted image fails instead of asking for its passphrase.
        let arguments = ["image", "--stdinpassphrase", "create", "from", "--format", "RAW", source.path, disk.path]
        do {
            try RunningTool.run(diskutil, arguments, stop: stop, whileRunning: checkRoom)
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
        try checkRoom()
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

    // Both pipes are read while it runs, so that neither fills. What `whileRunning` throws ends it.
    static func run(
        _ tool: URL, _ arguments: [String], stop: StopSignal?, whileRunning: () throws -> Void = {}
    ) throws {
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
        var refusal: (any Error)?
        while ended.wait(timeout: .now() + .milliseconds(20)) == .timedOut {
            guard !stopped, refusal == nil else { continue }
            if stop?.isRaised == true {
                stopped = true
                process.terminate()
            } else {
                do {
                    try whileRunning()
                } catch {
                    refusal = error
                    process.terminate()
                }
            }
        }
        read.wait()
        if stopped || stop?.isRaised == true { throw CancellationError() }
        if let refusal { throw refusal }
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
