#if DEBUG
    import Foundation
    import OSMatesApplication
    import OSMatesDomain
    import Synchronization

    // The Mac's memory pressure and thermal state that a suite feigns with `defaults write
    // com.osmates.OSMates.Daemon TestMemoryPressure critical` and `TestThermalState serious`, beside what macOS says
    // (ADR-0170): a change only, so that a value left from an earlier run does nothing. The suite writes `normal` and
    // `nominal` before it deletes them.
    final class TestHostConditions: NSObject, Sendable {
        let memory: Feigned<MemoryPressureLevel>
        let thermal: Feigned<ThermalLevel>
        nonisolated(unsafe) private var observations: [NSKeyValueObservation] = []

        init(memory real: any HostMemoryPressure, thermal realThermal: any HostThermalState) {
            memory = Feigned(key: "TestMemoryPressure", real: real.levels)
            thermal = Feigned(key: "TestThermalState", real: realThermal.levels)
            super.init()
            observations = [
                UserDefaults.standard.observe(\.testMemoryPressure) { [memory] _, _ in memory.read() },
                UserDefaults.standard.observe(\.testThermalState) { [thermal] _, _ in thermal.read() },
            ]
        }

        // macOS's levels, and the suite's changes, in the order they come.
        final class Feigned<Level: RawRepresentable & Sendable>: Sendable where Level.RawValue == String {
            let levels: AsyncStream<Level>
            private let continuation: AsyncStream<Level>.Continuation
            private let key: String
            private let last: Mutex<String?>
            private let reader: Task<Void, Never>

            init(key: String, real: AsyncStream<Level>) {
                let (levels, continuation) = AsyncStream.makeStream(of: Level.self)
                (self.levels, self.continuation, self.key) = (levels, continuation, key)
                last = Mutex(UserDefaults.standard.string(forKey: key))
                reader = Task {
                    for await level in real {
                        continuation.yield(level)
                    }
                }
            }

            deinit {
                reader.cancel()
                continuation.finish()
            }

            func read() {
                let value = UserDefaults.standard.string(forKey: key)
                let changed = last.withLock { last in
                    defer { last = value }
                    return last != value
                }
                if changed, let level = value.flatMap(Level.init(rawValue:)) {
                    continuation.yield(level)
                }
            }
        }
    }

    extension TestHostConditions.Feigned: HostMemoryPressure where Level == MemoryPressureLevel {}
    extension TestHostConditions.Feigned: HostThermalState where Level == ThermalLevel {}

    // Key-value observing follows a default by its name, which the property's Objective-C name is.
    extension UserDefaults {
        @objc(TestMemoryPressure) dynamic fileprivate var testMemoryPressure: String? {
            string(forKey: "TestMemoryPressure")
        }

        @objc(TestThermalState) dynamic fileprivate var testThermalState: String? {
            string(forKey: "TestThermalState")
        }
    }
#endif
