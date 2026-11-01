import Foundation
import MachO
import MetricKit
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The app's one MetricManager, made the first time the crash switch goes on and held from then on: Apple says to share
// one, as two iterating the sequence each get only some of the reports. Of its diagnostics only hangs are read, and
// only while the switch is on (ADR-0126 point 5). A binary gets the path where the app's own process loads its UUID,
// so the summary keeps Apple's names by point 4's rule; MetricKit gives a name and no path.
public final class MetricKitHangs: HangReports {
    private let state = Mutex<(reading: Task<Void, Never>?, continuation: AsyncStream<HangReading>.Continuation?)>(
        (nil, nil))

    public init() {}

    deinit {
        state.withLock { state in
            state.reading?.cancel()
            state.continuation?.finish()
        }
    }

    public func start() -> AsyncStream<HangReading> {
        let (stream, continuation) = AsyncStream.makeStream(of: HangReading.self)
        state.withLock { state in
            state.continuation?.finish()
            state.continuation = continuation
            guard state.reading == nil else { return }
            let manager = MetricManager()
            state.reading = Task.detached(priority: .utility) { [weak self] in
                for await report in manager.diagnosticReports {
                    guard let self else { return }
                    self.take(report)
                }
            }
        }
        return stream
    }

    public func stop() {
        state.withLock { state in
            state.continuation?.finish()
            state.continuation = nil
        }
    }

    private func take(_ report: MetricKit.DiagnosticReport) {
        guard let continuation = state.withLock({ $0.continuation }),
            let hang = Self.reading(report, loaded: Self.loadedImages())
        else { return }
        continuation.yield(hang)
    }

    // Nil for any result but a hang.
    static func reading(_ report: MetricKit.DiagnosticReport, loaded: [UUID: String]) -> HangReading? {
        guard case .hang(let hang) = report.result else { return nil }
        let tree = hang.callStackTree
        return HangReading(
            bundleIdentifier: report.environment.bundleIdentifier,
            applicationVersion: report.environment.applicationVersion, start: report.timeRange.start,
            seconds: hang.hangDuration.converted(to: .seconds).value,
            threads: tree.callStackThreads.prefix(ReportLimits.threads).map { thread in
                HangReading.Thread(
                    attributed: thread.threadAttributed ?? false, roots: thread.rootFrames.map { node($0, depth: 1) })
            },
            binaries: tree.binaryInfo.values.map {
                HangReading.Binary(uuid: $0.uuid, name: $0.name, path: loaded[$0.uuid])
            })
    }

    private static func node(_ frame: CallStackFrame, depth: Int) -> HangReading.Node {
        HangReading.Node(
            binary: frame.binaryUUID, offset: frame.offsetIntoBinaryTextSegment, samples: frame.sampleCount,
            children: depth < ReportLimits.depth ? frame.subFrames.map { node($0, depth: depth + 1) } : [])
    }

    // The images loaded in this process by their LC_UUID, through dyld's documented calls (dyld(3)).
    static func loadedImages() -> [UUID: String] {
        var images: [UUID: String] = [:]
        for index in 0..<_dyld_image_count() {
            guard let header = _dyld_get_image_header(index), let name = _dyld_get_image_name(index),
                let uuid = uuid(of: header)
            else { continue }
            images[uuid] = String(cString: name)
        }
        return images
    }

    private static func uuid(of header: UnsafePointer<mach_header>) -> UUID? {
        guard header.pointee.magic == MH_MAGIC_64 else { return nil }
        var command = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
        for _ in 0..<header.pointee.ncmds {
            let load = command.loadUnaligned(as: load_command.self)
            if load.cmd == LC_UUID {
                return UUID(uuid: command.loadUnaligned(as: uuid_command.self).uuid)
            }
            command = command.advanced(by: Int(load.cmdsize))
        }
        return nil
    }
}
