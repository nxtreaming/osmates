import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// A fault in a reader fails one creation, not osmatesd, which resumes downloads when it starts (ADR-0090).
public struct ImageUnpacker: Sendable {
    public static let argument = "--unpack-image"
    static let diskName = "disk.img"
    static let asifCopyName = "source.asif"

    enum Mode: Sendable {
        case process(URL)
        // The child's work in this process, which tests use.
        case inProcess(diskutil: URL)
    }

    let mode: Mode
    // What osmatesd allows before it runs its executable: none once an update replaced it (ADR-0093 point 5).
    private let allow: @Sendable () async throws -> Void

    public init(executable: URL, allow: @escaping @Sendable () async throws -> Void = {}) {
        mode = .process(executable)
        self.allow = allow
    }

    // For a tool or a test, which no download resumes at its start.
    public static let inThisProcess = ImageUnpacker(mode: .inProcess(diskutil: ASIFImage.diskutil))

    init(mode: Mode) {
        self.mode = mode
        allow = {}
    }

    struct Options: Hashable, Sendable {
        var format: ImageFormat?
        var limit: UInt64
        var check: Bool
    }

    // What the child prints on standard output.
    enum Outcome: Codable, Hashable, Sendable {
        case unpacked(DiskImageInfo)
        case refused(DiskImageProblem)
        case roomExceeded(needed: UInt64, available: UInt64)
        // A write the volume had no room for, which the creation resumes once it has (ADR-0104).
        case volumeFilled(volume: String)
        case failed(String)

        init(_ error: any Error) {
            switch error {
            case ImageError.unsupportedImage(let problem): self = .refused(problem)
            case ImageError.truncatedArchive: self = .refused(.truncated)
            case ImageError.invalidArchive(let reason): self = .refused(.malformed(reason))
            case ImageError.memberMissing: self = .refused(.noDisk)
            case ImageError.roomExceeded(let needed, let available):
                self = .roomExceeded(needed: needed, available: available)
            case let filled as VolumeFilled: self = .volumeFilled(volume: filled.volume)
            case let problem as DiskImageProblem: self = .refused(problem)
            default: self = .failed(String(describing: error))
            }
        }

        func result() throws -> DiskImageInfo {
            switch self {
            case .unpacked(let info): return info
            case .refused(let problem): throw ImageError.unsupportedImage(problem)
            case .roomExceeded(let needed, let available):
                throw ImageError.roomExceeded(needed: needed, available: available)
            case .volumeFilled(let volume): throw VolumeFilled(volume: volume)
            case .failed(let reason): throw ImageError.unpackerFailed(reason)
            }
        }
    }

    // MARK: - The parent

    // Unpacks `input` into `folder`'s disk.img, or with `check` only reads it. A failed or cancelled run deletes the
    // folder.
    func run(_ input: FileHandle, into folder: URL, options: Options) async throws -> DiskImageInfo {
        do {
            switch mode {
            case .process(let executable):
                try await allow()
                return try await runProcess(executable, input: input, folder: folder, options: options)
            case .inProcess(let diskutil):
                return try await runHere(input, folder: folder, options: options, diskutil: diskutil)
            }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    static func arguments(folder: URL, options: Options) -> [String] {
        var arguments = [argument, "--output", folder.path, "--limit", String(options.limit)]
        switch options.format {
        case .raw: arguments += ["--format", "raw"]
        case .qcow2: arguments += ["--format", "qcow2"]
        case .tarXZ(let member): arguments += ["--format", "tar-xz:\(member)"]
        case nil: break
        }
        if options.check {
            arguments.append("--check")
        }
        return arguments
    }

    private func runProcess(_ executable: URL, input: FileHandle, folder: URL, options: Options) async throws
        -> DiskImageInfo
    {
        let process = Process()
        process.executableURL = executable
        process.arguments = Self.arguments(folder: folder, options: options)
        process.standardInput = input
        process.qualityOfService = .utility
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        let launch = Launch()
        let (printed, written) = (PipeDrain(), PipeDrain())
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                process.terminationHandler = { _ in continuation.resume() }
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: ImageError.unpackerFailed(error.localizedDescription))
                    return
                }
                // Read while it runs, so that neither pipe fills and blocks it.
                printed.start(output.fileHandleForReading)
                written.start(errors.fileHandleForReading)
                if launch.ran() { process.terminate() }
            }
        } onCancel: {
            if launch.cancel() { process.terminate() }
        }
        let line = await printed.data()
        let said = String(decoding: await written.data(), as: UTF8.self)
        try Task.checkCancellation()
        if let line = line.split(separator: UInt8(ascii: "\n")).last,
            let outcome = try? JSONDecoder().decode(Outcome.self, from: Data(line))
        {
            return try outcome.result()
        }
        let ending =
            process.terminationReason == .uncaughtSignal
            ? "the unpacker ended with signal \(process.terminationStatus)"
            : "the unpacker ended with status \(process.terminationStatus)"
        throw ImageError.unpackerFailed(said.isEmpty ? ending : "\(ending): \(said)")
    }

    private func runHere(_ input: FileHandle, folder: URL, options: Options, diskutil: URL) async throws
        -> DiskImageInfo
    {
        let stop = StopSignal()
        let box = HandleBox(input)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<DiskImageInfo, any Error>) in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(
                        with: Result {
                            do {
                                return try Self.unpack(
                                    box.handle, into: folder, options: options, diskutil: diskutil, stop: stop)
                            } catch let error as CancellationError {
                                throw error
                            } catch {
                                // As the child's line says it.
                                return try Outcome(error).result()
                            }
                        })
                }
            }
        } onCancel: {
            stop.raise()
        }
    }

    // MARK: - The child

    // `arguments` follow `--unpack-image`. Returns the exit status.
    public static func answer(_ arguments: [String]) -> Int32 {
        answer(arguments, diskutil: ASIFImage.diskutil)
    }

    public static func answer(_ arguments: [String], diskutil: URL) -> Int32 {
        let stop = StopSignal()
        signal(SIGTERM, SIG_IGN)
        let terminated = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        terminated.setEventHandler {
            stop.raise()
            RunningTool.terminate()
            _exit(EXIT_FAILURE)
        }
        terminated.resume()
        let outcome: Outcome
        do {
            let (folder, options) = try parse(arguments)
            outcome = .unpacked(
                try unpack(FileHandle.standardInput, into: folder, options: options, diskutil: diskutil, stop: stop))
        } catch {
            outcome = Outcome(error)
        }
        if let line = try? JSONEncoder().encode(outcome) {
            FileHandle.standardOutput.write(line + Data("\n".utf8))
        }
        do {
            _ = try outcome.result()
            return EXIT_SUCCESS
        } catch {
            FileHandle.standardError.write(Data(String(describing: error).utf8))
            return EXIT_FAILURE
        }
    }

    static func parse(_ arguments: [String]) throws -> (URL, Options) {
        var folder: URL?
        var limit: UInt64?
        var format: ImageFormat?
        var check = false
        var rest = arguments[...]
        while let argument = rest.popFirst() {
            switch argument {
            case "--output":
                folder = rest.popFirst().map { URL(filePath: $0, directoryHint: .isDirectory) }
            case "--limit":
                limit = rest.popFirst().flatMap { UInt64($0) }
            case "--format":
                switch rest.popFirst() {
                case "raw": format = .raw
                case "qcow2": format = .qcow2
                case let value? where value.hasPrefix("tar-xz:"): format = .tarXZ(member: String(value.dropFirst(7)))
                default: throw ImageError.unpackerFailed("--format takes raw, qcow2 or tar-xz:<member>")
                }
            case "--check":
                check = true
            default:
                throw ImageError.unpackerFailed("unknown argument \(argument)")
            }
        }
        guard let folder, let limit else {
            throw ImageError.unpackerFailed("the output folder and the limit are required")
        }
        return (folder, Options(format: format, limit: limit, check: check))
    }

    // Detects the format unless the catalog names it, counts what the disk will allocate and refuses more than the
    // limit, writes disk.img sparse, and checks that a new machine's firmware finds an arm64 loader on it.
    static func unpack(
        _ handle: FileHandle, into folder: URL, options: Options, diskutil: URL, stop: StopSignal
    ) throws -> DiskImageInfo {
        let input = try ImageInput(handle)
        let format: DiskImageFormat
        switch options.format {
        case .raw: format = .raw
        case .qcow2: format = .qcow2
        case .tarXZ: format = .xz
        case nil:
            let head = try input.read(at: 0, count: DiskImageFormat.headLength)
            let tail =
                input.size >= UInt64(DiskImageFormat.tailLength)
                ? try input.read(at: input.size - UInt64(DiskImageFormat.tailLength), count: DiskImageFormat.tailLength)
                : Data()
            format = try DiskImageFormat.detect(head: head, tail: tail, size: input.size)
        }
        let disk = folder.appending(path: diskName)
        var info = try unpack(
            input, handle, format: format, to: disk, folder: folder, options: options,
            diskutil: diskutil, stop: stop)
        info.fileSize = input.size
        return info
    }

    private static func unpack(
        _ input: ImageInput, _ handle: FileHandle, format: DiskImageFormat, to disk: URL, folder: URL,
        options: Options, diskutil: URL, stop: StopSignal
    ) throws -> DiskImageInfo {
        switch format {
        case .raw:
            guard input.size % 512 == 0, input.size >= DiskImageFormat.smallestRaw else {
                throw DiskImageProblem.rawSize(input.size)
            }
            guard input.size <= SparseFileWriter.largestDisk else { throw DiskImageProblem.tooLarge(input.size) }
            let extents = try input.dataExtents()
            let allocated = extents.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
            try checkRoom(allocated, options.limit)
            if options.check {
                let boot = try EFIBootCheck.check(size: input.size) { try input.read(exactly: $1, at: $0) }
                return DiskImageInfo(format: .raw, virtualSize: input.size, allocated: allocated, bootLoader: boot)
            }
            let writer = try SparseFileWriter(creating: disk, stop: stop, limit: options.limit)
            for extent in extents {
                var offset = extent.lowerBound
                while offset < extent.upperBound {
                    let chunk = try input.read(at: offset, count: Int(min(1 << 20, extent.upperBound - offset)))
                    guard !chunk.isEmpty else { throw DiskImageProblem.truncated }
                    try writer.write(chunk, at: offset)
                    offset += UInt64(chunk.count)
                }
            }
            try writer.finish(size: input.size)
            return try checked(disk, format: .raw, allocated: writer.written)
        case .qcow2:
            let reader = try QCOW2Reader(input)
            let allocated = try reader.allocation()
            try checkRoom(allocated, options.limit)
            if options.check {
                let boot = try EFIBootCheck.check(size: reader.header.size) { try reader.read(at: $0, count: $1) }
                return DiskImageInfo(
                    format: .qcow2, virtualSize: reader.header.size, allocated: allocated, bootLoader: boot)
            }
            let writer = try SparseFileWriter(creating: disk, stop: stop, limit: options.limit)
            try reader.read(into: writer)
            return try checked(disk, format: .qcow2, allocated: writer.written)
        case .xz:
            guard !options.check else { return DiskImageInfo(format: .xz) }
            let member: String? =
                if case .tarXZ(let member) = options.format { member } else { nil }
            try unpackXZ(handle, member: member, to: disk, limit: options.limit, stop: stop)
            return try checked(disk, format: .xz, allocated: nil)
        case .asif:
            guard !options.check else { return DiskImageInfo(format: .asif) }
            // The copy and the RAW's data.
            try checkRoom(input.size * 2, options.limit)
            let copy = folder.appending(path: asifCopyName)
            let writer = try SparseFileWriter(creating: copy, stop: stop)
            var offset: UInt64 = 0
            while offset < input.size {
                let chunk = try input.read(at: offset, count: 1 << 20)
                guard !chunk.isEmpty else { throw DiskImageProblem.truncated }
                try writer.write(chunk, at: offset)
                offset += UInt64(chunk.count)
            }
            try writer.finish(size: input.size)
            defer { try? FileManager.default.removeItem(at: copy) }
            try ASIFImage.convert(copy, to: disk, diskutil: diskutil, stop: stop)
            return try checked(disk, format: .asif, allocated: nil)
        }
    }

    private static func checkRoom(_ needed: UInt64, _ limit: UInt64) throws {
        guard needed <= limit else { throw ImageError.roomExceeded(needed: needed, available: limit) }
    }

    // The unpacked disk's boot check, through its own file.
    private static func checked(_ disk: URL, format: DiskImageFormat, allocated: UInt64?) throws -> DiskImageInfo {
        let handle = try FileHandle(forReadingFrom: disk)
        defer { try? handle.close() }
        let input = try ImageInput(handle)
        let boot = try EFIBootCheck.check(size: input.size) { try input.read(exactly: $1, at: $0) }
        var status = stat()
        let taken = fstat(handle.fileDescriptor, &status) == 0 ? UInt64(status.st_blocks) * 512 : nil
        return DiskImageInfo(format: format, virtualSize: input.size, allocated: allocated ?? taken, bootLoader: boot)
    }

    // xz around a RAW disk, or around a tar whose disk.raw, or single regular file, is the disk.
    private static func unpackXZ(_ handle: FileHandle, member: String?, to disk: URL, limit: UInt64, stop: StopSignal)
        throws
    {
        guard lseek(handle.fileDescriptor, 0, SEEK_SET) == 0 else {
            throw ImageError.unpackerFailed("the image cannot be read: \(String(cString: strerror(errno)))")
        }
        // A tar's headers and sparse maps come on top of its disk's bytes.
        let source = try ByteSource.xz(handle, limit: SparseFileWriter.largestDisk + (64 << 20))
        let head = try source.peek(upTo: DiskImageFormat.headLength)
        guard head.count >= 512 else { throw DiskImageProblem.truncated }
        if member != nil || TarReader.isHeader(head.prefix(512)) {
            try unpackTar(source, member: member, to: disk, limit: limit, stop: stop)
            return
        }
        try refuseInsideXZ(head: head, tail: Data())
        let writer = try SparseFileWriter(creating: disk, stop: stop, limit: limit)
        var offset: UInt64 = 0
        var tail = Data()
        while let chunk = try source.read(upTo: 1 << 20) {
            try writer.write(chunk, at: offset)
            offset += UInt64(chunk.count)
            tail = (tail + chunk).suffix(DiskImageFormat.tailLength)
        }
        try refuseInsideXZ(head: Data(), tail: tail)
        guard offset % 512 == 0, offset >= DiskImageFormat.smallestRaw else { throw DiskImageProblem.rawSize(offset) }
        try writer.finish(size: offset)
    }

    // What the stream holds, told by its content as a file's format is: anything but RAW is refused with its fix.
    private static func refuseInsideXZ(head: Data, tail: Data) throws {
        let kind: String
        do throws(DiskImageProblem) {
            guard let format = try DiskImageFormat.identify(head: head, tail: tail) else { return }
            kind = format.kind
        } catch {
            guard let found = error.kind else { throw error }
            kind = found
        }
        throw DiskImageProblem.insideXZ(kind)
    }

    // With no member named, the first regular file that can be a disk is the disk unless a disk.raw follows; macOS's
    // tar writes a file's extended attributes as an AppleDouble `._` entry before it.
    private static func unpackTar(_ source: ByteSource, member: String?, to disk: URL, limit: UInt64, stop: StopSignal)
        throws
    {
        var archive = TarReader(source)
        var regularFiles = 0
        var candidate = false
        var refusal: DiskImageProblem?
        while let entry = try archive.next() {
            let name = URL(filePath: entry.name).lastPathComponent
            guard entry.isRegularFile, !name.hasPrefix("._") else { continue }
            regularFiles += 1
            let isDisk = member.map { entry.name == $0 || entry.name == "./" + $0 } ?? (name == "disk.raw")
            guard isDisk || (member == nil && !candidate) else { continue }
            let problem: DiskImageProblem? =
                if entry.size % 512 != 0 || entry.size < DiskImageFormat.smallestRaw {
                    .rawSize(entry.size)
                } else if entry.size > SparseFileWriter.largestDisk {
                    .tooLarge(entry.size)
                } else {
                    nil
                }
            if let problem {
                if isDisk { throw problem }
                refusal = refusal ?? problem
                continue
            }
            try archive.read(entry, into: SparseFileWriter(creating: disk, stop: stop, limit: limit))
            if isDisk { return }
            candidate = true
        }
        if let member { throw ImageError.memberMissing(member) }
        guard regularFiles == 1 else { throw DiskImageProblem.noDisk }
        if let refusal { throw refusal }
        guard candidate else { throw DiskImageProblem.noDisk }
    }
}

// A cancel that comes before the child runs finds nothing to end, so the child is ended as soon as it runs.
private final class Launch: Sendable {
    private let state = Mutex((running: false, cancelled: false))

    // True when a cancel came first.
    func ran() -> Bool {
        state.withLock { state in
            state.running = true
            return state.cancelled
        }
    }

    // True when the child runs.
    func cancel() -> Bool {
        state.withLock { state in
            state.cancelled = true
            return state.running
        }
    }
}

// A pipe read to its end on a thread of its own.
private final class PipeDrain: Sendable {
    private let state = Mutex<(data: Data?, waiter: CheckedContinuation<Data, Never>?)>((nil, nil))

    func start(_ handle: FileHandle) {
        let box = HandleBox(handle)
        Thread {
            let data = box.handle.readDataToEndOfFile()
            let waiter = self.state.withLock { state in
                state.data = data
                defer { state.waiter = nil }
                return state.waiter
            }
            waiter?.resume(returning: data)
        }.start()
    }

    func data() async -> Data {
        await withCheckedContinuation { continuation in
            let read = state.withLock { state in
                if state.data == nil { state.waiter = continuation }
                return state.data
            }
            if let read { continuation.resume(returning: read) }
        }
    }
}

// A handle another thread reads; nothing else uses it meanwhile.
final class HandleBox: @unchecked Sendable {
    let handle: FileHandle

    init(_ handle: FileHandle) {
        self.handle = handle
    }
}
