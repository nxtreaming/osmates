import OSMatesApplication

// One window's view of the Mac's displays changing: `began` at the first change of a burst, as macOS posts several
// for one display plugged or one lid closed, and `settled` once none came for `settleTime` (ADR-0170).
@MainActor
public final class ScreenChangeFollower {
    private var following: Task<Void, Never>?
    private var settle: Task<Void, Never>?

    public init(
        changes: any HostScreenChanges, settleTime: Duration = DisplayWindowSizing.settleTime,
        clock: any Clock<Duration> = ContinuousClock(), began: @escaping @MainActor () -> Void,
        settled: @escaping @MainActor () -> Void
    ) {
        following = Task { [weak self] in
            for await _ in changes.changes {
                guard let self, !Task.isCancelled else { return }
                if settle == nil {
                    began()
                }
                settle?.cancel()
                settle = Task { [weak self] in
                    do {
                        try await clock.sleep(for: settleTime)
                    } catch {
                        return
                    }
                    self?.settle = nil
                    settled()
                }
            }
        }
    }

    public func stop() {
        following?.cancel()
        settle?.cancel()
        following = nil
        settle = nil
    }

    isolated deinit {
        following?.cancel()
        settle?.cancel()
    }
}
