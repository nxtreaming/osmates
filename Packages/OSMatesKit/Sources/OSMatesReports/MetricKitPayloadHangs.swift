import Foundation
import MetricKit
import OSMatesApplication
import OSMatesDomain
import Synchronization

// MetricKit's reports of this Mac's macOS: MetricManager from macOS 27 on, MXMetricManager's payloads before it
// (ADR-0126 point 5, ADR-0219).
public enum MetricKitReports {
    public static func hangs(on macOS: HostMacOS) -> any HangReports {
        if macOS.has(.metricManager), #available(macOS 27.0, *) {
            return MetricKitHangs()
        }
        return MetricKitPayloadHangs()
    }
}

// The hangs of MXMetricManager's diagnostic payloads. Its subscriber is added the first time the crash switch goes on and
// kept from then on, as MetricKitHangs keeps its manager; readings pass only while the switch is on. Each hang's call
// stacks are its documented JSON (MXCallStackTree.jsonRepresentation()).
public final class MetricKitPayloadHangs: HangReports {
    private let subscriber = PayloadSubscriber()
    private let subscribed = Mutex(false)

    public init() {}

    // The subscriber is its own object: MetricKit never gets one that is going away.
    deinit {
        subscriber.finish()
        if subscribed.withLock({ $0 }) {
            MXMetricManager.shared.remove(subscriber)
        }
    }

    public func start() -> AsyncStream<HangReading> {
        let stream = subscriber.open()
        let subscribes = subscribed.withLock { subscribed in
            defer { subscribed = true }
            return !subscribed
        }
        if subscribes {
            MXMetricManager.shared.add(subscriber)
        }
        return stream
    }

    public func stop() {
        subscriber.finish()
    }

    // The tree's threads and frames, cut at ReportLimits' threads and depth, and its binaries by the frames' UUIDs;
    // nil for JSON that is not a call stack tree.
    static func reading(
        json: Data, bundleIdentifier: String, applicationVersion: String, start: Date, seconds: Double,
        loaded: [UUID: String]
    ) -> HangReading? {
        guard let tree = try? JSONDecoder().decode(CallStackTree.self, from: json) else { return nil }
        var binaries: [UUID: String] = [:]
        func node(_ frame: CallStackTree.Frame, depth: Int) -> HangReading.Node {
            let uuid = frame.binaryUUID.flatMap(UUID.init(uuidString:))
            if let uuid, let name = frame.binaryName, binaries[uuid] == nil {
                binaries[uuid] = name
            }
            return HangReading.Node(
                binary: uuid, offset: frame.offsetIntoBinaryTextSegment, samples: frame.sampleCount,
                children: depth < ReportLimits.depth
                    ? (frame.subFrames ?? []).map { node($0, depth: depth + 1) } : [])
        }
        let threads = tree.callStacks.prefix(ReportLimits.threads).map { stack in
            HangReading.Thread(
                attributed: stack.threadAttributed ?? false,
                roots: (stack.callStackRootFrames ?? []).map { node($0, depth: 1) })
        }
        return HangReading(
            bundleIdentifier: bundleIdentifier, applicationVersion: applicationVersion, start: start, seconds: seconds,
            threads: Array(threads),
            binaries: binaries.sorted { $0.key.uuidString < $1.key.uuidString }.map {
                HangReading.Binary(uuid: $0.key, name: $0.value, path: loaded[$0.key])
            })
    }

    // Apple's documented keys of MXCallStackTree's JSON.
    struct CallStackTree: Decodable {
        struct Stack: Decodable {
            var threadAttributed: Bool?
            var callStackRootFrames: [Frame]?
        }

        struct Frame: Decodable {
            var binaryUUID: String?
            var binaryName: String?
            var offsetIntoBinaryTextSegment: UInt64?
            var sampleCount: Int?
            var subFrames: [Frame]?
        }

        var callStacks: [Stack]
    }
}

private final class PayloadSubscriber: NSObject, MXMetricManagerSubscriber, Sendable {
    private let continuation = Mutex<AsyncStream<HangReading>.Continuation?>(nil)

    func open() -> AsyncStream<HangReading> {
        let (stream, continuation) = AsyncStream.makeStream(of: HangReading.self)
        self.continuation.withLock { current in
            current?.finish()
            current = continuation
        }
        return stream
    }

    func finish() {
        continuation.withLock { current in
            current?.finish()
            current = nil
        }
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        guard let continuation = continuation.withLock({ $0 }) else { return }
        let loaded = LoadedImages.byUUID()
        for payload in payloads {
            for hang in payload.hangDiagnostics ?? [] {
                guard
                    let reading = MetricKitPayloadHangs.reading(
                        json: hang.callStackTree.jsonRepresentation(),
                        bundleIdentifier: hang.metaData.bundleIdentifier,
                        applicationVersion: hang.applicationVersion, start: payload.timeStampBegin,
                        seconds: hang.hangDuration.converted(to: .seconds).value, loaded: loaded)
                else { continue }
                continuation.yield(reading)
            }
        }
    }
}
