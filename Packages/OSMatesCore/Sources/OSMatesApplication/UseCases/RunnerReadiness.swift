import Foundation
import OSMatesDomain

// The worker's check of the guest's network and clock once its agent answers (ADR-0078).
struct RunnerReadiness {
    enum ClockSet {
        case succeeded
        case failed(String)
    }

    var task: Task<Void, Never>?
    // The last set of the guest's clock, until it is read back.
    var clockSet: ClockSet?
    // This boot's verdict; nil until there is one.
    var network: GuestNetwork?
    // The last verdict an event recorded, which a new boot keeps, so that only a change is recorded.
    var recordedNetwork: GuestNetwork?
    var clock: GuestClock?
    var checkedAt: Date?
    // The agent's first answer of the connection plus `addressWithin`; a pause holds what is left of it.
    var addressDeadline: ContinuousClock.Instant?
    var heldAddressTime: Duration?
    // After a restore or a network move, until a verdict is recorded: the guest's link went down and up, and it may
    // still have the old run's address or wait for DHCP.
    var linkChanged = false
    // The verdict before the Mac slept, until the check after the wake has decided whether to join again (ADR-0109).
    var afterWake: GuestNetwork?
}

extension VirtualMachineRunner {
    var currentReadiness: GuestReadiness? {
        guard let network = readiness.network else { return nil }
        return GuestReadiness(
            network: network, clock: readiness.clock ?? .unchecked(reason: "the guest agent has not been asked yet"),
            checkedAt: readiness.checkedAt ?? .now)
    }

    func agentAnswered() {
        if readiness.addressDeadline == nil {
            readiness.addressDeadline = .now + timing.addressWithin
        }
    }

    // A guest that restarted, or an agent that connected again, as after a restart Virtualization.framework does not
    // report, is checked afresh: its old verdict goes, and the address gets a new window, since the agent can start
    // before DHCP answers.
    func forgetReadiness() {
        readiness.task?.cancel()
        readiness.task = nil
        readiness.addressDeadline = nil
        readiness.heldAddressTime = nil
        guard readiness.network != nil else { return }
        readiness.network = nil
        if assignment?.spec.network != nil {
            publish { $0.network = nil }
        }
    }

    // After a restore on a network of the worker's own, or a network move, the guest's link goes down for 2 seconds and
    // the guest renews its address (ADR-0078 decision 4). The address gets a new window, which the agent's answer on a
    // new connection starts again, and within it no internet or no name service is checked again, not recorded.
    func linkChanges() {
        readiness.linkChanged = true
        if pauseReason != nil {
            readiness.heldAddressTime = timing.addressWithin
        } else {
            readiness.addressDeadline = .now + timing.addressWithin
        }
    }

    // One check at a time, off the event loop; a trigger while one runs starts it over. A held guest is checked once
    // it runs again.
    func startReadinessCheck() {
        readiness.task?.cancel()
        readiness.task = nil
        guard pauseReason == nil, readyAgent() != nil else { return }
        readiness.task = Task {
            await runReadinessCheck()
            // A cancelled check was replaced or held, and the task is no longer this one.
            if !Task.isCancelled {
                readiness.task = nil
            }
        }
    }

    // True when it held a check that had not finished.
    @discardableResult
    func holdReadinessCheck() -> Bool {
        let wasChecking = readiness.task != nil
        readiness.task?.cancel()
        readiness.task = nil
        if let deadline = readiness.addressDeadline, readiness.heldAddressTime == nil {
            readiness.heldAddressTime = max(deadline - .now, .zero)
        }
        return wasChecking
    }

    func resumeReadinessCheck() {
        if let held = readiness.heldAddressTime {
            readiness.addressDeadline = .now + held
            readiness.heldAddressTime = nil
        }
        startReadinessCheck()
    }

    func setNetwork(_ network: GuestNetwork) async {
        readiness.network = network
        readiness.checkedAt = .now
        await showNetwork(network)
    }

    // In the window, the library and the events, before the guest's readiness has it, as for a run without its network
    // device, which shows from the start while the readiness waits for the agent and the clock.
    func showNetwork(_ network: GuestNetwork) async {
        publish { $0.network = network }
        guard readiness.recordedNetwork != network else { return }
        readiness.recordedNetwork = network
        log("The guest's network: \(network)")
        await record(.networkChanged(network))
    }

    // Guest time minus the Mac's, read right after a set, so that what the guest's own time service does later is
    // not counted.
    func readBackClock(with agent: any GuestAgent) async {
        guard let set = readiness.clockSet else { return }
        readiness.clockSet = nil
        var setError: String?
        if case .failed(let error) = set {
            setError = error
        }
        let sent = timing.hostTime()
        let info = try? await Self.withTimeout(timing.heartbeatTimeout) { try await agent.info() }
        let received = timing.hostTime()
        guard info != nil || setError != nil else { return }
        let clock = GuestReadinessCheck.clock(
            guestTime: info?.time, sentAt: sent, receivedAt: received, setError: setError)
        let isChange = !Self.sameVerdict(readiness.clock, clock)
        readiness.clock = clock
        if isChange {
            log("The guest's clock: \(clock)")
            await record(.clockChanged(clock))
        }
    }

    private static func sameVerdict(_ previous: GuestClock?, _ current: GuestClock) -> Bool {
        switch (previous, current) {
        case (.synced?, .synced): true
        case (.drifted(_, let before, let beforeError)?, .drifted(_, let now, let nowError)):
            before == now && beforeError == nowError
        case (.unchecked(let before)?, .unchecked(let now)): before == now
        default: false
        }
    }

    // A connected guest, or one on a host-only network, is not probed again until something changes; any other
    // verdict is checked again.
    private func runReadinessCheck() async {
        await waitForAnswers()
        if let agent = readyAgent() {
            await readBackClock(with: agent)
        }
        guard assignment?.spec.network != nil else { return await setNetwork(.off) }
        // A detached run has no link to check (ADR-0086 decision 14).
        if let detached = detachedNetwork { return await setNetwork(detached) }
        while !Task.isCancelled, let agent = readyAgent() {
            guard let network = await checkNetwork(with: agent) else { return }
            if awaitsLink(after: network) {
                try? await Task.sleep(for: timing.addressPoll)
                continue
            }
            readiness.linkChanged = false
            await setNetwork(network)
            if await joinsAfterWake(network, with: agent) { return }
            if network == .connected || hostOnlyNetwork != nil { return }
            if case .restricted = network { return }
            try? await Task.sleep(for: timing.readinessRecheck)
        }
    }

    // A guest connected before the Mac slept and without internet after it, in two checks `wakeRecheck` apart while the
    // Mac's own path is steady through a route that is not a tunnel, joins its network again, once per wake (ADR-0109).
    // True once it asked the join.
    private func joinsAfterWake(_ network: GuestNetwork, with agent: any GuestAgent) async -> Bool {
        guard readiness.afterWake == .connected else { return false }
        guard Self.lacksInternet(network), await waitForSteadyHostPath() else {
            if !Task.isCancelled {
                readiness.afterWake = nil
            }
            return false
        }
        try? await Task.sleep(for: timing.wakeRecheck)
        guard !Task.isCancelled, let again = await checkNetwork(with: agent) else { return false }
        await setNetwork(again)
        readiness.afterWake = nil
        guard Self.lacksInternet(again), isHostPathSteady else { return false }
        joinNetwork(because: .wake(again))
        return true
    }

    private static func lacksInternet(_ network: GuestNetwork) -> Bool {
        switch network {
        case .noAddress, .noDNS, .isolated: true
        default: false
        }
    }

    // A usable path is not an answer from the internet, which OSMates does not ask for: the route is a lookup.
    private var isHostPathSteady: Bool {
        guard let steady = internetPath?.steadiness(), steady >= timing.pathSteady,
            let route = hostNetwork.internetRoute(), !route.isTunnel
        else { return false }
        return true
    }

    // False after `pathWait`, or when the task was cancelled.
    private func waitForSteadyHostPath() async -> Bool {
        let started = SuspendingClock.now
        while !Task.isCancelled {
            if isHostPathSteady { return true }
            guard SuspendingClock.now - started < timing.pathWait else { return false }
            try? await Task.sleep(for: min(timing.addressPoll, timing.pathSteady), clock: .suspending)
        }
        return false
    }

    // A snapshot's hold answers nothing, nor does a silent agent, which gets heartbeats alone (ADR-0071); a pause
    // cancels the check.
    private func waitForAnswers() async {
        while isGuestHeld || !isAgentAnswering, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func awaitsLink(after network: GuestNetwork) -> Bool {
        guard readiness.linkChanged, let deadline = readiness.addressDeadline, ContinuousClock.now < deadline else {
            return false
        }
        switch network {
        case .isolated, .noDNS: return true
        default: return false
        }
    }

    // The network's name when the machine is on a host-only network.
    private var hostOnlyNetwork: String? {
        guard case .vmnet(let network, _, _)? = assignment?.spec.network, network.mode == .hostOnly else { return nil }
        return network.name
    }

    // Nil once the task is cancelled or the agent has gone.
    private func checkNetwork(with agent: any GuestAgent) async -> GuestNetwork? {
        var info: GuestInfo?
        while !Task.isCancelled {
            await waitForAnswers()
            info = try? await Self.withTimeout(timing.heartbeatTimeout) { try await agent.info() }
            guard agent.isConnected else { return nil }
            if let info, GuestReadinessCheck.hasAddress(info.addresses) { break }
            let deadline = readiness.addressDeadline ?? .now
            if ContinuousClock.now >= deadline {
                if readiness.network != .noAddress {
                    await setNetwork(.noAddress)
                }
                // The rule after a wake judges this verdict too.
                if readiness.afterWake == .connected, info != nil {
                    return .noAddress
                }
                try? await Task.sleep(for: timing.addressRecheck)
            } else {
                try? await Task.sleep(for: min(timing.addressPoll, deadline - .now))
            }
        }
        guard !Task.isCancelled, let info else { return nil }
        // Its filter would answer the probes: what the filter saw stands in for them (ADR-0086 decision 14).
        if let restricted = restrictedNetwork { return restricted }
        // A host-only network does not reach the Mac's name servers; its lease shows the link (ADR-0148).
        if let hostOnlyNetwork {
            return .hostOnly(network: hostOnlyNetwork)
        }
        let hostNetwork = hostNetwork
        let route: (IPv4Address) -> HostRoute? = { hostNetwork.route(toward: $0) }
        let servers = hostNetwork.nameservers()
        let internet = hostNetwork.internetRoute()
        let targets = GuestReadinessCheck.targets(servers: servers, internet: internet, route: route)
        // The guest gets the full DNS budget; the outer wait also covers the agent round trip.
        let probeTimeout = timing.probeTimeout
        let check: NetworkCheck
        do {
            check = try await Self.withTimeout(timing.heartbeatTimeout + probeTimeout, on: timing.probeClock) {
                try await agent.checkNetwork(
                    targets.map { "\($0):\(GuestReadinessCheck.dnsPort)" }, lookup: true, timeout: probeTimeout)
            }
        } catch {
            guard !Task.isCancelled, agent.isConnected else { return nil }
            // The reason is OSMates' own; the agent's answer goes to the worker's log (ADR-0102).
            log("The guest agent could not check the network: \(error)")
            return .unchecked(reason: "the guest agent could not check it; the worker log has its answer")
        }
        guard !Task.isCancelled else { return nil }
        return GuestReadinessCheck.network(
            addresses: info.addresses, internet: internet, servers: servers, targets: targets, check: check,
            route: route)
    }
}
