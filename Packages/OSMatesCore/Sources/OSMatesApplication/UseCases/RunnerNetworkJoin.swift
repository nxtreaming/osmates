import Foundation
import OSMatesDomain

// Why the machine's network is joined again (ADR-0010, ADR-0109).
enum NetworkJoin: Equatable, Sendable {
    case daemonRestarted
    // The guest had no internet after the Mac woke.
    case wake(GuestNetwork)
    // Virtualization.framework dropped the attachment after the start window.
    case attachmentDropped
    // The Mac's internet route went into a tunnel, out of one or to another (ADR-0078 point 12, amended).
    case uplinkChanged(NetworkUplink)
    // osmatesd made the machine's shared network again for the Mac's new uplink (ADR-0078, amended 2026-12-08).
    case sharedNetworkMade(SharedNetworkJoin)
}

extension NetworkJoin {
    var uplink: NetworkUplink? {
        if case .uplinkChanged(let uplink) = self { uplink } else { nil }
    }

    var sharedNetwork: SharedNetworkJoin? {
        if case .sharedNetworkMade(let join) = self { join } else { nil }
    }

    // A join onto the network of a new lease of osmatesd's, which a detached run takes too, staying detached.
    var takesNewLease: Bool {
        switch self {
        case .daemonRestarted, .sharedNetworkMade: true
        case .wake, .attachmentDropped, .uplinkChanged: false
        }
    }
}

// One join at a time; one asked while another waits for its turn is served by it, and fails with it.
struct NetworkJoins {
    var asked = 0
    var served = 0
    var reasons: [NetworkJoin] = []
    let turns = TurnQueue()
    var lastLossJoin: SuspendingClock.Instant?
    // The last join's, which the tickets it served and that wait for their turn behind it take up.
    var lastError: (any Error)?
}

extension VirtualMachineRunner {
    // In a task of its own, so that the readiness check it starts after the join can replace the one that asked. Each
    // join takes the assignment's lease when it runs. A join after a lost attachment waits while the guest is held and
    // comes at most every `lossJoinEvery`.
    @discardableResult
    func joinNetwork(because reason: NetworkJoin) -> Task<Void, any Error> {
        Task {
            if reason == .attachmentDropped {
                await waitForLossJoin()
            }
            networkJoins.asked += 1
            let ticket = networkJoins.asked
            networkJoins.reasons.append(reason)
            try await withNetworkTurn {
                guard networkJoins.served < ticket else {
                    if let error = networkJoins.lastError { throw error }
                    return
                }
                let reasons = networkJoins.reasons
                networkJoins.reasons = []
                networkJoins.served = networkJoins.asked
                do {
                    try await join(because: reasons)
                    networkJoins.lastError = nil
                } catch {
                    networkJoins.lastError = error
                    throw error
                }
            }
        }
    }

    // A network the run makes for itself follows the Mac's uplink; osmatesd's and one a spec names the interface of
    // keep theirs.
    static func followsUplink(_ attachment: NetworkAttachment?) -> Bool {
        switch attachment {
        case .nat?: true
        case .vmnet(let spec, .worker, _)?: spec.followsUplink
        case .vmnet(_, .daemon, _)?, nil: false
        }
    }

    // The route is read a moment after the Mac's paths change, as a VPN adds its routes after its interface, and every
    // `uplinkPoll` besides; each new uplink joins a network made for it.
    func watchUplink(from start: NetworkUplink) async {
        var last = start
        await HostPathReads.run(
            hostNetwork: hostNetwork, settle: timing.uplinkSettle, poll: timing.uplinkPoll, clock: timing.clock
        ) {
            let uplink = hostNetwork.uplink()
            guard uplink != last else { return true }
            last = uplink
            log("The Mac's internet route goes through \(uplink) now; joining a network made for it.")
            joinNetwork(because: .uplinkChanged(uplink))
            return true
        }
    }

    // vmnet keeps a subnet while any interface runs on it, so osmatesd remakes the network only after this (ADR-0078).
    public func leaveSharedNetwork() async throws {
        guard let machine, !hasLetGo else { return }
        try await withNetworkTurn {
            log("osmatesd makes the machine's shared network again for the Mac's new uplink; leaving it.")
            await machine.leaveNetwork()
        }
    }

    public func joinSharedNetwork(_ join: SharedNetworkJoin) async throws {
        guard let lease = join.lease else {
            let reason = join.failure ?? "osmatesd could not make \(join.network) again."
            // osmatesd tries again at each read of the route and sends the same failure each time.
            guard readiness.network != .lost(reason: reason) else { return }
            log("The machine has no network: \(reason)")
            await reportNetworkJoin("Network connection lost: \(reason)")
            await setNetwork(.lost(reason: reason))
            return
        }
        takeSharedNetwork(lease)
        guard machine != nil else { return }
        try await joinNetwork(because: .sharedNetworkMade(join)).value
    }

    private func waitForLossJoin() async {
        while isGuestHeld, !hasLetGo {
            try? await Task.sleep(for: .milliseconds(100))
        }
        if let last = networkJoins.lastLossJoin {
            try? await sleep(until: last + timing.lossJoinEvery)
        }
        networkJoins.lastLossJoin = guestNow
    }

    // A detached run joins only a restarted osmatesd's new network, and stays detached on it (ADR-0086).
    private func join(because reasons: [NetworkJoin]) async throws {
        guard let machine, !hasLetGo, await machine.isRunning else { return }
        guard !isEgressDetached || reasons.contains(where: \.takesNewLease) else { return }
        for case .wake(let network) in reasons {
            let detail = "The network did not come back after the Mac woke (\(network)); joining it again."
            log(detail)
            await reportNetworkJoin(detail)
        }
        do {
            try await machine.reconnectNetwork(to: assignment?.sharedNetwork)
        } catch {
            log("The machine could not join its network again: \(error)")
            throw error
        }
        let detail =
            if reasons.contains(.daemonRestarted) {
                "Joined a new shared network after osmatesd restarted."
            } else if let made = reasons.lazy.compactMap(\.sharedNetwork).last {
                made.keptSubnet
                    ? "Joined \(made.network) again, which now goes out through \(made.uplink)."
                    : "Joined \(made.network) again, which now goes out through \(made.uplink) on a new subnet, so the "
                        + "guest takes a new address."
            } else if let uplink = reasons.lazy.compactMap(\.uplink).last {
                "Joined a network that goes out through \(uplink)."
            } else {
                "Joined the network again."
            }
        log(detail)
        if reasons.contains(.daemonRestarted) {
            await report(state, detail: detail)
        } else {
            await reportNetworkJoin(detail)
        }
        guard !isEgressDetached else { return }
        linkChanges()
        startReadinessCheck()
    }

    // A paused machine's report keeps its reason's detail.
    private func reportNetworkJoin(_ detail: String) async {
        guard state == .running else { return }
        await report(.running, detail: detail)
    }

    private func withNetworkTurn(_ body: () async throws -> Void) async throws {
        try await networkJoins.turns.run(body)
    }
}
