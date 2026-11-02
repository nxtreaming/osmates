import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain

// Reads OSMates' own RAW disk only, so it runs in osmatesd (ADR-0147 point 8).
public struct DiskExport: DiskExporter {
    public init() {}

    public func isRegularFile(_ destination: FileHandle) -> Bool {
        var status = stat()
        return fstat(destination.fileDescriptor, &status) == 0 && status.st_mode & S_IFMT == S_IFREG
    }

    public func volume(of destination: FileHandle) throws -> ExportVolume {
        let descriptor = destination.fileDescriptor
        var status = statfs()
        guard fstatfs(descriptor, &status) == 0 else {
            throw ImageError.writeFailed("the file", String(cString: strerror(errno)))
        }
        let mount = withUnsafeBytes(of: status.f_mntonname) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        let folder = URL(filePath: mount, directoryHint: .isDirectory)
        let values = try? folder.resourceValues(forKeys: [
            .volumeLocalizedNameKey, .volumeAvailableCapacityForImportantUsageKey,
        ])
        // Purgeable space counts, as for a creation (ADR-0147 point 8).
        let free = UInt64(status.f_bavail) * UInt64(status.f_bsize)
        let important = values?.volumeAvailableCapacityForImportantUsage.map { UInt64(max($0, 0)) }
        let bits = fpathconf(descriptor, _PC_FILESIZEBITS)
        let largest: UInt64? = bits > 0 && bits < 64 ? (UInt64(1) << UInt64(bits - 1)) - 1 : nil
        return ExportVolume(
            name: values?.volumeLocalizedName ?? mount, available: max(free, important ?? 0), largestFile: largest,
            keepsHoles: fpathconf(descriptor, _PC_MIN_HOLE_SIZE) > 0)
    }

    public func measure(_ source: FileHandle, format: DiskExportFormat, keepsHoles: Bool) throws
        -> (size: UInt64, needed: UInt64)
    {
        let disk = try RawDisk(ImageInput(source))
        switch format {
        case .raw:
            guard keepsHoles else { return (disk.size, disk.size) }
            let needed = try disk.allocatedBytes() + SparseFileWriter.filledGap
            return (disk.size, min(needed, disk.size))
        case .qcow2:
            let clusters = QCOW2Writer.clusters(of: try disk.allocatedRanges(), size: disk.size)
            return (disk.size, QCOW2Writer.needed(size: disk.size, data: clusters.bytes))
        }
    }

    public func empty(_ destination: FileHandle) throws {
        guard ftruncate(destination.fileDescriptor, 0) == 0 else {
            throw ImageError.writeFailed(Self.path(of: destination) ?? "the file", String(cString: strerror(errno)))
        }
    }

    public func write(
        _ source: FileHandle, format: DiskExportFormat, into destination: FileHandle,
        progress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> UInt64 {
        let stop = StopSignal()
        let input = try ImageInput(source)
        let path = Self.path(of: destination) ?? "the file"
        let descriptor = destination.fileDescriptor
        do {
            return try await withTaskCancellationHandler {
                try await Self.detached {
                    let disk = try RawDisk(input)
                    switch format {
                    case .raw:
                        let total = try disk.allocatedBytes()
                        let writer = SparseFileWriter(handed: descriptor, name: path, stop: stop)
                        try disk.copy(into: writer) { progress($0, total) }
                    case .qcow2:
                        let writer = try QCOW2Writer(handed: descriptor, path: path, size: disk.size, stop: stop)
                        _ = try writer.write(disk, progress: progress)
                    }
                    return Self.taken(descriptor)
                }
            } onCancel: {
                stop.raise()
            }
        } catch {
            // A cut or failed export leaves an empty file, which the client deletes when it made it.
            _ = ftruncate(descriptor, 0)
            if error is CancellationError || stop.isRaised { throw CancellationError() }
            throw error
        }
    }

    // The copy runs off the cooperative pool: it blocks on the disk for as long as it takes.
    private static func detached<Result: Sendable>(_ work: @escaping @Sendable () throws -> Result) async throws
        -> Result
    {
        try await withCheckedThrowingContinuation { continuation in
            Thread {
                continuation.resume(with: Swift.Result { try work() })
            }.start()
        }
    }

    // What the file takes, as `du` counts it.
    static func taken(_ descriptor: Int32) -> UInt64 {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { return 0 }
        return UInt64(max(status.st_blocks, 0)) * 512
    }

    static func path(of handle: FileHandle) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(handle.fileDescriptor, F_GETPATH, &buffer) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}
