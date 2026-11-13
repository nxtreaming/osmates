#if DEBUG
    import Foundation
    import OSMatesApplication
    import OSMatesDomain
    import Synchronization

    // The Mac's memory pressure and thermal state that a suite feigns with `defaults write
    // com.osmates.OSMates.Daemon TestMemoryPressure critical` and `TestThermalState serious`, beside what macOS says
    // (ADR-0170): a change only, so that a value left from an earlier run does nothing. The suite writes `normal` and
    // `nominal` before it deletes them.
    final class TestHostConditions: Sendable {
        let memory: Feigned<MemoryPressureLevel>
        let thermal: Feigned<ThermalLevel>
        // osmatesd runs dispatchMain() and no run loop, which key-value observing of defaults needs.
        private let timer: any DispatchSourceTimer

        init(memory real: any HostMemoryPressure, thermal realThermal: any HostThermalState) {
            memory = Feigned(key: "TestMemoryPressure", real: real.levels)
            thermal = Feigned(key: "TestThermalState", real: realThermal.levels)
            timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
            timer.setEventHandler { [memory, thermal] in
                // Another process's `defaults write` reaches this one's cache only once it synchronizes.
                CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
                memory.read()
                thermal.read()
            }
            timer.activate()
        }

        deinit {
            timer.cancel()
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
#endif
