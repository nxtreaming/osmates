import Foundation
import OSMatesApplication
import OSMatesDomain
import os

// A listener the helper keeps in step with osmatesd's state: This Network's (ADR-0151 point 2).
public protocol DeviceListening: RemoteListener {
    func update(_ state: RemoteHelperState) async
}

extension DeviceListener: DeviceListening {}

// Exits when nothing is on and no dial runs, osmatesd is silent 10 seconds or of another build (ADR-0150 point 3,
// ADR-0151 point 5).
public actor RemoteHelper {
    public struct Timing: Sendable {
        // osmatesd answers within this, past a wait it was asked for.
        public var silence: Duration
        public var wait: Duration
        public var sweep: Duration
        // A port another process still holds, such as a helper that drains, is tried again for this long.
        public var bind: Duration
        public var bindRetry: Duration

        public init(
            silence: Duration = .seconds(10), wait: Duration = .seconds(30), sweep: Duration = .seconds(60),
            bind: Duration = .seconds(30), bindRetry: Duration = .seconds(2)
        ) {
            self.silence = silence
            self.wait = wait
            self.sweep = sweep
            self.bind = bind
            self.bindRetry = bindRetry
        }
    }

    public enum Exit: Hashable, Sendable {
        // Status 0, which launchd's KeepAlive leaves alone; osmatesd starts the helper when something turns on.
        case nothingOn
        case osmatesdSilent
        case otherBuild
        case drained
        // Status 1: launchd starts it again later.
        case cannotListen(String)

        public var status: Int32 {
            if case .cannotListen = self { 1 } else { 0 }
        }
    }

    public typealias Dial =
        @Sendable (
            RemoteDial, _ thisMac: DeviceFingerprint?, _ answering: @escaping @Sendable () async -> Void
        ) async -> Void

    public struct Network: Sendable {
        public var service: any RemoteDeviceHelperService
        // Closes out `state`'s machine networks before it takes a connection; throws a DeviceKeyFailure when the key
        // needs the person.
        public var listen: @Sendable (RemoteHelperState) async throws -> any DeviceListening
        // Returns once the connection the dial made ends; `thisMac` is the key the paired Macs know. It calls
        // `answering` before it hands osmatesd its socket, and ends soon after a cancel.
        public var dial: Dial
        // May wait on the keychain's dialog for as long as the person takes.
        public var key: @Sendable (DeviceKeyRequest, _ thisMac: DeviceFingerprint?) async -> DeviceKeyOutcome
        public var sessions: any DeviceSessionEndpoint
        // Browsed while the listener listens: a browse macOS refuses says Bonjour doesn't announce this Mac either,
        // since the listener's own announcement fails without a word (TN3179).
        public var nearby: (any NearbyMacs)?

        public init(
            service: any RemoteDeviceHelperService,
            listen: @escaping @Sendable (RemoteHelperState) async throws -> any DeviceListening,
            dial: @escaping Dial,
            key: @escaping @Sendable (DeviceKeyRequest, _ thisMac: DeviceFingerprint?) async -> DeviceKeyOutcome = {
                _, _ in .refused(.unreadable)
            },
            sessions: any DeviceSessionEndpoint, nearby: (any NearbyMacs)? = nil
        ) {
            self.service = service
            self.listen = listen
            self.dial = dial
            self.key = key
            self.sessions = sessions
            self.nearby = nearby
        }
    }

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "remote")

    private let daemon: any RemoteHelperService
    private let hello: RemoteHelperHello
    private let endpoint: any RemoteEndpoint
    // Local's listener on one loopback address, at LocalListener's port.
    private let listen: @Sendable (_ host: String) async throws -> any RemoteListener
    private let network: Network?
    // The browser at the tailnet name (ADR-0174), and cloud clients at its Funnel name (ADR-0194).
    private let tailnet: TailnetService?
    private let cloud: CloudService?
    private let timing: Timing
    private var listener: (any RemoteListener)?
    private var ipv6Listener: (any RemoteListener)?
    private var networkListener: (any DeviceListening)?
    // The browse of the listener that listens now; an update of an earlier one that was already under way says nothing.
    private var browsing: (task: Task<Void, Never>, number: Int)?
    private var browses = 0
    private var reported: RemoteNetworkState?
    private var dialing: [RemoteDialID: Task<Void, Never>] = [:]
    // The dials that began to hand osmatesd their socket, which its state then drops; a dial it drops otherwise, it
    // stopped waiting for, and the dial is cancelled.
    private var answering: Set<RemoteDialID> = []
    // The person's ask of the device key under way, off the path that follows osmatesd's state, and the last one taken.
    private var keying: Task<Void, Never>?
    private var keyAsked: UInt64 = 0
    // SIGTERM's drain, which `run` waits for before it returns, so that the process exits after the handover.
    private var draining: Task<Void, Never>?

    public init(
        daemon: any RemoteHelperService, hello: RemoteHelperHello = RemoteHelperHello(fingerprint: nil),
        endpoint: any RemoteEndpoint, listen: @escaping @Sendable (_ host: String) async throws -> any RemoteListener,
        network: Network? = nil, tailnet: TailnetService? = nil, cloud: CloudService? = nil,
        timing: Timing = Timing()
    ) {
        self.daemon = daemon
        self.hello = hello
        self.endpoint = endpoint
        self.listen = listen
        self.network = network
        self.tailnet = tailnet
        self.cloud = cloud
        self.timing = timing
    }

    private var holders: [any RemoteSessionHolder] {
        [endpoint] + (network.map { [$0.sessions] } ?? []) + (cloud.map { [$0] } ?? [])
    }

    // Something is on, osmatesd waits for a dial or the device key, or a dial's connection or a key's ask still runs.
    private func isNeeded(_ state: RemoteHelperState) -> Bool {
        state.needsHelper || !dialing.isEmpty || keying != nil
    }

    public func run() async -> Exit {
        let state: RemoteHelperState
        do {
            let hello = hello
            state = try await withLimit(timing.silence) { try await self.daemon.helperHello(hello) }
        } catch {
            return await end(Self.exit(for: error))
        }
        guard isNeeded(state) else { return await end(.nothingOn) }
        if let failure = await follow(state) { return await end(failure) }
        let sweeping = Task { [holders, timing] in
            while !Task.isCancelled {
                try? await Task.sleep(for: timing.sweep)
                for holder in holders {
                    await holder.sweep()
                }
            }
        }
        defer { sweeping.cancel() }
        var sequence = state.sequence
        var silentSince: ContinuousClock.Instant?
        while draining == nil {
            do {
                let after = sequence
                let next = try await withLimit(timing.wait + timing.silence) {
                    try await self.daemon.helperState(after: after, waiting: self.timing.wait)
                }
                silentSince = nil
                sequence = next.sequence
                guard isNeeded(next) else { return await end(.nothingOn) }
                if let failure = await follow(next) { return await end(failure) }
            } catch is Silent {
                return await end(.osmatesdSilent)
            } catch {
                let exit = Self.exit(for: error)
                guard exit == .osmatesdSilent else { return await end(exit) }
                let since = silentSince ?? .now
                silentSince = since
                if ContinuousClock.now - since >= timing.silence { return await end(.osmatesdSilent) }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        return await end(.drained)
    }

    private func follow(_ state: RemoteHelperState) async -> Exit? {
        guard draining == nil else { return nil }
        for holder in holders {
            await holder.keep(open: state.open, detached: state.detached, sequence: state.sequence)
        }
        if let network {
            await followNetwork(state, network)
        }
        guard draining == nil else { return nil }
        await tailnet?.follow(state)
        guard draining == nil else { return nil }
        await cloud?.follow(state)
        guard draining == nil else { return nil }
        if !state.settings.local, listener != nil {
            await closeLocal()
        }
        guard state.settings.local, listener == nil else { return nil }
        let deadline = ContinuousClock.now + timing.bind
        while true {
            do {
                let opened = try await listen(LocalListener.host)
                // A drain that began meanwhile has closed the listeners already.
                guard draining == nil else {
                    await opened.close()
                    return nil
                }
                listener = opened
                break
            } catch {
                guard ContinuousClock.now < deadline else {
                    Self.logger.fault("osmates-remoted cannot listen: \(String(describing: error), privacy: .public)")
                    return .cannotListen(String(describing: error))
                }
                try? await Task.sleep(for: timing.bindRetry)
            }
        }
        await listenOnIPv6()
        return nil
    }

    // A program that holds [::1]:7330 leaves Local on 127.0.0.1 alone (ADR-0150 point 4).
    private func listenOnIPv6() async {
        let local = "\(LocalListener.host) and [\(LocalListener.ipv6Host)] port \(LocalListener.port)"
        do {
            let opened = try await listen(LocalListener.ipv6Host)
            guard draining == nil, listener != nil else {
                await opened.close()
                return
            }
            ipv6Listener = opened
            Self.logger.notice("osmates-remoted listens on \(local, privacy: .public)")
        } catch {
            let reason = String(describing: error)
            Self.logger.error(
                "osmates-remoted listens on \(LocalListener.url, privacy: .public) alone: \(reason, privacy: .public)")
        }
    }

    // ::1 first, so that a helper that binds 127.0.0.1 after this one finds [::1] free too.
    private func closeLocal() async {
        let (ipv4, ipv6) = (listener, ipv6Listener)
        (listener, ipv6Listener) = (nil, nil)
        await ipv6?.close()
        await ipv4?.close()
    }

    // A port 7331 another program holds fails This Network alone, which osmatesd shows; Local goes on. The listener has
    // the state's machine networks before osmatesd hears it listens, and each state's before the next state is asked
    // for, which is how osmatesd knows a new network is closed out (ADR-0151 point 2).
    private func followNetwork(_ state: RemoteHelperState, _ network: Network) async {
        if state.settings.network, networkListener == nil {
            let deadline = ContinuousClock.now + timing.bind
            while networkListener == nil {
                do {
                    let opened = try await network.listen(state)
                    guard draining == nil else {
                        await opened.close()
                        return
                    }
                    networkListener = opened
                    Self.logger.notice("osmates-remoted listens on port \(DeviceProtocol.port, privacy: .public)")
                    await report(.listening, to: network)
                    browse(network)
                } catch let failure as DeviceKeyFailure {
                    // Asking again won't change it: the person allows the key or makes a new one.
                    Self.logger.error("This Network waits for its key: \(failure.problem.rawValue, privacy: .public)")
                    await report(.keyRefused(failure.problem), to: network)
                    break
                } catch {
                    guard ContinuousClock.now < deadline else {
                        Self.logger.error(
                            "This Network cannot listen: \(String(describing: error), privacy: .public)")
                        await report(.failed(String(describing: error)), to: network)
                        break
                    }
                    try? await Task.sleep(for: timing.bindRetry)
                }
            }
        } else if !state.settings.network, let open = networkListener {
            networkListener = nil
            stopBrowsing()
            await open.close()
            await network.sessions.closeAll()
            await report(.off, to: network)
        }
        await networkListener?.update(state)
        guard draining == nil else { return }
        let asked = Set(state.dials.map(\.id))
        for (id, task) in dialing where !asked.contains(id) && !answering.contains(id) {
            task.cancel()
        }
        for dial in state.dials where dialing[dial.id] == nil {
            dialing[dial.id] = Task {
                await network.dial(dial, state.thisMac) { await self.answers(dial.id) }
                self.dialEnded(dial.id)
            }
        }
        if let request = state.keyRequest, request.number > keyAsked, keying == nil {
            keyAsked = request.number
            keying = Task {
                let outcome = await network.key(request, state.thisMac)
                await self.keyDone(renewed: request.action == .renew && outcome.isReady)
                try? await network.service.deviceKeyDone(request, outcome)
            }
        }
    }

    // A new key serves from a new listener, which the state after osmatesd hears of it brings.
    private func keyDone(renewed: Bool) async {
        keying = nil
        guard renewed, let open = networkListener else { return }
        networkListener = nil
        stopBrowsing()
        reported = nil
        await open.close()
    }

    private func browse(_ network: Network) {
        guard let nearby = network.nearby else { return }
        stopBrowsing()
        browses += 1
        let number = browses
        let task = Task {
            for await update in nearby.browse() {
                await self.browsed(update, number: number, network)
            }
        }
        browsing = (task, number)
    }

    private func browsed(_ update: NearbyMacsUpdate, number: Int, _ network: Network) async {
        guard browsing?.number == number, networkListener != nil, draining == nil else { return }
        await report(update == .localNetworkDenied ? .localNetworkDenied : .listening, to: network)
    }

    private func stopBrowsing() {
        browsing?.task.cancel()
        browsing = nil
    }

    private func answers(_ id: RemoteDialID) {
        answering.insert(id)
    }

    private func dialEnded(_ id: RemoteDialID) {
        dialing[id] = nil
        answering.remove(id)
    }

    private func report(_ state: RemoteNetworkState, to network: Network) async {
        guard reported != state else { return }
        reported = state
        try? await network.service.reportNetwork(state)
    }

    // SIGTERM, from launchd at a logout, an unregister or an update: osmatesd keeps the sessions for the next helper.
    public func drain() async {
        let task = draining ?? Task { await self.closeAndHandOff() }
        draining = task
        await task.value
    }

    private func closeAndHandOff() async {
        await closeListeners()
        await handOff()
    }

    private func closeListeners() async {
        await closeLocal()
        stopBrowsing()
        await networkListener?.close()
        networkListener = nil
        await tailnet?.close()
        await cloud?.close()
        for task in dialing.values {
            task.cancel()
        }
        keying?.cancel()
    }

    // An osmatesd that cannot be reached ends the sessions in 2 minutes by itself.
    private func handOff() async {
        var drained: [RemoteDetachedSession] = []
        for holder in holders {
            drained += await holder.drain()
        }
        let sessions = drained
        guard !sessions.isEmpty else { return }
        do {
            try await withLimit(timing.silence) { try await self.daemon.handOff(sessions) }
        } catch {
            Self.logger.error("The sessions could not be handed over: \(String(describing: error), privacy: .public)")
        }
    }

    // A drain under way decides the exit: the process ends once its sessions are handed over.
    private func end(_ exit: Exit) async -> Exit {
        if let draining {
            await draining.value
            Self.logger.notice("osmates-remoted ends: drained")
            return .drained
        }
        await closeListeners()
        switch exit {
        case .otherBuild, .osmatesdSilent: await handOff()
        default:
            for holder in holders {
                await holder.closeAll()
            }
        }
        Self.logger.notice("osmates-remoted ends: \(String(describing: exit), privacy: .public)")
        return exit
    }

    static func exit(for error: any Error) -> Exit {
        if case ServiceError.otherBuild = error { return .otherBuild }
        return .osmatesdSilent
    }

    // The request is cancelled when the limit passes first.
    private func withLimit<Value: Sendable>(
        _ limit: Duration, _ body: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await withThrowingTaskGroup(of: Value?.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(for: limit)
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let value = first else { throw Silent() }
            return value
        }
    }

    private struct Silent: Error {}
}
