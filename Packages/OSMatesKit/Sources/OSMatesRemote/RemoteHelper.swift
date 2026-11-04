import Foundation
import OSMatesApplication
import OSMatesDomain
import os

// Exits when nothing is on, osmatesd is silent 10 seconds or of another build (ADR-0150 point 3).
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

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "remote")

    private let daemon: any RemoteHelperService
    private let endpoint: any RemoteEndpoint
    private let listen: @Sendable () async throws -> any RemoteListener
    private let timing: Timing
    private var listener: (any RemoteListener)?
    // SIGTERM's drain, which `run` waits for before it returns, so that the process exits after the handover.
    private var draining: Task<Void, Never>?

    public init(
        daemon: any RemoteHelperService, endpoint: any RemoteEndpoint,
        listen: @escaping @Sendable () async throws -> any RemoteListener, timing: Timing = Timing()
    ) {
        self.daemon = daemon
        self.endpoint = endpoint
        self.listen = listen
        self.timing = timing
    }

    public func run() async -> Exit {
        let state: RemoteHelperState
        do {
            state = try await withLimit(timing.silence) { try await self.daemon.helperHello() }
        } catch {
            return await end(Self.exit(for: error))
        }
        guard state.settings.servesAnything else { return await end(.nothingOn) }
        if let failure = await follow(state) { return await end(failure) }
        let sweeping = Task { [endpoint, timing] in
            while !Task.isCancelled {
                try? await Task.sleep(for: timing.sweep)
                await endpoint.sweep()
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
                guard next.settings.servesAnything else { return await end(.nothingOn) }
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

    // Listens while Local is on, and keeps only the sessions osmatesd still has.
    private func follow(_ state: RemoteHelperState) async -> Exit? {
        guard draining == nil else { return nil }
        await endpoint.keep(open: state.open, detached: state.detached, sequence: state.sequence)
        guard state.settings.local, listener == nil else { return nil }
        let deadline = ContinuousClock.now + timing.bind
        while true {
            do {
                listener = try await listen()
                Self.logger.notice("osmates-remoted listens on \(LocalListener.url, privacy: .public)")
                return nil
            } catch {
                guard ContinuousClock.now < deadline else {
                    Self.logger.fault("osmates-remoted cannot listen: \(String(describing: error), privacy: .public)")
                    return .cannotListen(String(describing: error))
                }
                try? await Task.sleep(for: timing.bindRetry)
            }
        }
    }

    // SIGTERM, from launchd at a logout, an unregister or an update: osmatesd keeps the sessions for the next helper.
    public func drain() async {
        let task = draining ?? Task { await self.closeAndHandOff() }
        draining = task
        await task.value
    }

    private func closeAndHandOff() async {
        await listener?.close()
        listener = nil
        await handOff()
    }

    // An osmatesd that cannot be reached ends the sessions in 2 minutes by itself.
    private func handOff() async {
        let sessions = await endpoint.drain()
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
        await listener?.close()
        listener = nil
        switch exit {
        case .otherBuild, .osmatesdSilent: await handOff()
        default: await endpoint.closeAll()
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
