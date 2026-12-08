import OSMatesDomain

// A VPN adds its routes and domains after its interface, so a read waits `settle` after a path change (ADR-0078).
enum HostPathReads {
    static func run(
        hostNetwork: any HostNetwork, settle: Duration, poll: Duration, clock: any Clock<Duration>,
        isolation: isolated (any Actor)? = #isolation, read: () async -> Bool
    ) async {
        let (reads, reader) = AsyncStream.makeStream(of: Duration.self, bufferingPolicy: .bufferingNewest(1))
        let changes = hostNetwork.pathChanges()
        let forwarding = Task {
            for await _ in changes { reader.yield(settle) }
        }
        let ticking = Task {
            reader.yield(.zero)
            while !Task.isCancelled {
                try? await clock.sleep(for: poll)
                reader.yield(.zero)
            }
        }
        defer {
            forwarding.cancel()
            ticking.cancel()
            reader.finish()
        }
        for await wait in reads {
            if wait > .zero {
                try? await clock.sleep(for: wait)
            }
            guard !Task.isCancelled, await read() else { return }
        }
    }
}
