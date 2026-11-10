import Dispatch
import OSMatesApplication
import OSMatesDomain

// The Mac's memory pressure from dispatch's memory pressure source, on a queue of its own (ADR-0170). Dispatch tells
// changes only: the first level comes with the first change.
public final class DispatchMemoryPressure: HostMemoryPressure {
    public let levels: AsyncStream<MemoryPressureLevel>
    private let continuation: AsyncStream<MemoryPressureLevel>.Continuation
    private let source: DispatchSourceMemoryPressure

    public init() {
        (levels, continuation) = AsyncStream.makeStream(
            of: MemoryPressureLevel.self, bufferingPolicy: .bufferingNewest(8))
        source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: DispatchQueue(label: "com.osmates.OSMates.memory-pressure", qos: .utility))
        source.setEventHandler { [weak self] in
            guard let self else { return }
            continuation.yield(Self.level(of: source.data))
        }
        source.resume()
    }

    deinit {
        source.cancel()
        continuation.finish()
    }

    static func level(of event: DispatchSource.MemoryPressureEvent) -> MemoryPressureLevel {
        if event.contains(.critical) { return .critical }
        if event.contains(.warning) { return .warning }
        return .normal
    }
}
