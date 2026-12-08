import OSMatesDomain

// When to read what the Mac's network paths decide: at once, `settle` after each change Network.framework reports, as a
// VPN adds its routes and domains after its interface, and every `poll` besides (ADR-0078 point 12, amended). `read`
// runs once at a time and returns false to stop.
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
