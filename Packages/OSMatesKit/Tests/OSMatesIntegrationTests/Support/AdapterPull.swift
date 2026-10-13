import Foundation
import OSMatesPlatform

// A person pulls the Mac's power adapter and puts it back at the prompts, on a Mac with a battery and with
// OSMATES_PULL_ADAPTER set (ADR-0050).
extension IntegrationEnvironment {
    static var pullsAdapter: Bool {
        ProcessInfo.processInfo.environment["OSMATES_PULL_ADAPTER"] != nil && HostPowerSource().battery() != nil
    }

    // When macOS said the adapter went out or in, on both clocks.
    static func awaitAdapter(online: Bool, timeout: Duration = .seconds(120)) async throws -> (
        ContinuousClock.Instant, Date
    ) {
        print(online ? "Plug the power adapter back in." : "Pull the power adapter.")
        let source = HostPowerSource()
        let (seen, continuation) = AsyncStream.makeStream(of: (ContinuousClock.Instant, Date).self)
        source.onChange {
            if source.battery()?.isOnExternalPower == online {
                continuation.yield((.now, Date()))
            }
        }
        defer { source.onChange(nil) }
        let timer = Task {
            try await Task.sleep(for: timeout)
            continuation.finish()
        }
        defer { timer.cancel() }
        for await instant in seen {
            return instant
        }
        throw CommandFailure(
            command: "the power adapter", output: "macOS did not see it \(online ? "in" : "out") within \(timeout)")
    }
}
