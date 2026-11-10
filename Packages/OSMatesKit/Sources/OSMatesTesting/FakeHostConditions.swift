import OSMatesApplication
import OSMatesDomain

// The Mac's memory pressure as a test drives it (ADR-0170).
public final class FakeHostMemoryPressure: HostMemoryPressure {
    public let levels: AsyncStream<MemoryPressureLevel>
    private let continuation: AsyncStream<MemoryPressureLevel>.Continuation

    public init() {
        (levels, continuation) = AsyncStream.makeStream(of: MemoryPressureLevel.self)
    }

    public func send(_ level: MemoryPressureLevel) {
        continuation.yield(level)
    }

    public func finish() {
        continuation.finish()
    }
}

// The Mac's thermal state as a test drives it, nominal until it changes (ADR-0170).
public final class FakeHostThermalState: HostThermalState {
    public let levels: AsyncStream<ThermalLevel>
    private let continuation: AsyncStream<ThermalLevel>.Continuation

    public init(_ level: ThermalLevel = .nominal) {
        (levels, continuation) = AsyncStream.makeStream(of: ThermalLevel.self)
        continuation.yield(level)
    }

    public func send(_ level: ThermalLevel) {
        continuation.yield(level)
    }

    public func finish() {
        continuation.finish()
    }
}

// The Mac's displays changing as a test drives it (ADR-0170).
public final class FakeHostScreenChanges: HostScreenChanges {
    public let changes: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    public init() {
        (changes, continuation) = AsyncStream.makeStream(of: Void.self)
    }

    public func change() {
        continuation.yield()
    }
}
