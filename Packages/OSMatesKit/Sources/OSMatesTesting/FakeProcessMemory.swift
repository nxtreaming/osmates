import OSMatesApplication
import OSMatesDomain
import Synchronization

// Each read takes the script's next, and the last stays once it runs out; nil is a failed read (ADR-0149).
public final class FakeProcessMemory: ProcessMemory {
    private let state: Mutex<(script: [ProcessFootprint?], last: ProcessFootprint?, reads: Int)>

    public init(_ script: [ProcessFootprint?] = []) {
        state = Mutex((script, nil, 0))
    }

    // Footprints in MiB, each its own peak so far.
    public convenience init(mebibytes: [UInt64]) {
        self.init(Self.reads(mebibytes: mebibytes))
    }

    public static func reads(mebibytes: [UInt64], peakFrom start: UInt64 = 0) -> [ProcessFootprint?] {
        var peak = start
        return mebibytes.map { size in
            peak = max(peak, size << 20)
            return ProcessFootprint(current: size << 20, peak: peak)
        }
    }

    public func then(_ reads: [ProcessFootprint?]) {
        state.withLock { $0.script += reads }
    }

    public var reads: Int {
        state.withLock { $0.reads }
    }

    public func footprint() -> ProcessFootprint? {
        state.withLock { state in
            state.reads += 1
            guard !state.script.isEmpty else { return state.last }
            let read = state.script.removeFirst()
            state.last = read
            return read
        }
    }
}
