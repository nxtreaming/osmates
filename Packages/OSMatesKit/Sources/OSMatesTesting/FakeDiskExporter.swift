import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The export's writer as a test sets it: the destination's kind and volume, a write that fills it, one held until
// released or cancelled, and what it wrote (ADR-0147).
public final class FakeDiskExporter: DiskExporter, Sendable {
    private struct State {
        var regular = true
        var volume = ExportVolume(name: "Scratch", available: 100 << 30, largestFile: nil, keepsHoles: true)
        var size: UInt64 = 64 << 30
        var needed: UInt64?
        var fills = false
        var holds = false
        var writes: [DiskExportFormat] = []
        var cancelled = 0
    }

    private let state = Mutex(State())

    public init() {}

    public func setRegularFile(_ regular: Bool) {
        state.withLock { $0.regular = regular }
    }

    // What a qcow2 file takes; RAW takes what the clone holds, or the size where the volume keeps no holes.
    public func setNeeded(_ needed: UInt64?) {
        state.withLock { $0.needed = needed }
    }

    public func setVolume(_ volume: ExportVolume) {
        state.withLock { $0.volume = volume }
    }

    public func setSize(_ size: UInt64) {
        state.withLock { $0.size = size }
    }

    public func fillVolume(_ fills: Bool) {
        state.withLock { $0.fills = fills }
    }

    public func hold(_ holds: Bool) {
        state.withLock { $0.holds = holds }
    }

    public var writes: [DiskExportFormat] { state.withLock(\.writes) }
    public var cancelled: Int { state.withLock(\.cancelled) }

    public func isRegularFile(_ destination: FileHandle) -> Bool {
        state.withLock(\.regular)
    }

    public func volume(of destination: FileHandle) throws -> ExportVolume {
        state.withLock(\.volume)
    }

    public func measure(_ source: FileHandle, format: DiskExportFormat, keepsHoles: Bool) throws
        -> (size: UInt64, needed: UInt64)
    {
        let (size, needed) = state.withLock { ($0.size, $0.needed) }
        let held = (try? source.seekToEnd()) ?? 0
        if format == .qcow2, let needed { return (size, needed) }
        return (size, keepsHoles ? held : size)
    }

    public func empty(_ destination: FileHandle) throws {
        try destination.truncate(atOffset: 0)
    }

    public func write(
        _ source: FileHandle, format: DiskExportFormat, into destination: FileHandle,
        progress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> UInt64 {
        let fills = state.withLock { state in
            state.writes.append(format)
            return state.fills
        }
        try source.seek(toOffset: 0)
        let data = try source.readToEnd() ?? Data()
        progress(UInt64(data.count) / 2, UInt64(data.count))
        if fills {
            try destination.truncate(atOffset: 0)
            throw VolumeFilled(volume: state.withLock(\.volume.name))
        }
        do {
            while state.withLock(\.holds) {
                try await Task.sleep(for: .milliseconds(10))
            }
            try Task.checkCancellation()
        } catch {
            state.withLock { $0.cancelled += 1 }
            try destination.truncate(atOffset: 0)
            throw error
        }
        try destination.write(contentsOf: data)
        progress(UInt64(data.count), UInt64(data.count))
        return UInt64(data.count)
    }
}
