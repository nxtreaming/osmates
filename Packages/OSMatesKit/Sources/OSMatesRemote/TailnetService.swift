import Foundation
import OSMatesApplication
import OSMatesDomain
import os

// A Tailnet listener the service keeps in step with osmatesd's machine networks.
public protocol TailnetListening: RemoteListener {
    func update(machineNetworks: [IPRange]) async
}

extension TailnetWebListener: TailnetListening {}

// The browser at this Mac's tailnet name, while the person has it on: Tailscale's name and certificate, the listener,
// its sessions and Web Push. Tailscale is asked for nothing while it is off (ADR-0174).
public actor TailnetService {
    public typealias Listen =
        @Sendable (TailnetSelf, TailnetIdentity, WebEndpoint, [IPRange]) async throws -> any TailnetListening
    public typealias Identity = @Sendable (String, TailnetName) throws -> TailnetIdentity

    public struct Timing: Sendable {
        // A failed start is tried again after this, for Tailscale coming up or the person turning HTTPS on.
        public var retry: Duration
        // Tailscale renews the certificate itself; the listener asks for it again this often and reloads a new one.
        public var renew: Duration

        public init(retry: Duration = .seconds(60), renew: Duration = .seconds(12 * 60 * 60)) {
            self.retry = retry
            self.renew = renew
        }
    }

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "remote")

    private let source: any TailnetSource
    private let service: any RemotePasskeyHelperService
    private let endpoint: @Sendable (TailnetName) -> WebEndpoint
    private let listen: Listen
    private let identity: Identity
    private let sessions: WebSessions
    private let push: WebPushSender?
    // Cloud Clients serve under the same name and certificate (ADR-0194).
    private let cloud: CloudService?
    private let timing: Timing
    private var on = false
    private var machineNetworks: [IPRange] = []
    private var passkeys: [TailnetPasskey] = []
    private var serving: (name: TailnetName, listener: any TailnetListening, notValidAfter: Date)?
    private var starting: Task<Void, Never>?
    private var renewing: Task<Void, Never>?
    private var reported: TailnetState?

    public init(
        source: any TailnetSource, service: any RemotePasskeyHelperService,
        endpoint: @escaping @Sendable (TailnetName) -> WebEndpoint, listen: @escaping Listen,
        identity: @escaping Identity = { try TailnetIdentity(pem: $0, name: $1) }, sessions: WebSessions,
        push: WebPushSender?, cloud: CloudService? = nil, timing: Timing = Timing()
    ) {
        self.source = source
        self.service = service
        self.endpoint = endpoint
        self.listen = listen
        self.identity = identity
        self.sessions = sessions
        self.push = push
        self.cloud = cloud
        self.timing = timing
    }

    public var name: TailnetName? { serving?.name }

    public func follow(_ state: RemoteHelperState) async {
        machineNetworks = state.machineNetworks
        passkeys = state.passkeys
        await sessions.follow(state.passkeys)
        if state.settings.tailnet {
            on = true
            await serving?.listener.update(machineNetworks: machineNetworks)
            if serving == nil, starting == nil {
                starting = Task { await self.keepStarting() }
            }
        } else if on {
            await close()
            await report(.off)
        }
        await push?.follow(passkeys, serving: serving?.name)
    }

    // The listener closes and every page's session ends.
    public func close() async {
        on = false
        starting?.cancel()
        starting = nil
        renewing?.cancel()
        renewing = nil
        await serving?.listener.close()
        serving = nil
        await sessions.endAll()
        await push?.stop()
        await cloud?.tailnet(nil, nil)
    }

    private func keepStarting() async {
        await report(.starting)
        while on, serving == nil, !Task.isCancelled {
            do {
                try await start()
                break
            } catch let problem as TailnetProblem {
                Self.logger.error("The tailnet name isn't served: \(problem.reason, privacy: .public)")
                await report(.failed(problem))
                await cloud?.tailnetFailed(problem)
            } catch {
                await report(.failed(.cannotListen(String(describing: error))))
            }
            try? await Task.sleep(for: timing.retry)
        }
        starting = nil
    }

    private func start() async throws {
        let found = try await source.status()
        guard found.issuesCertificates else { throw TailnetProblem.httpsOff(found.name) }
        let pem = try await source.certificate(for: found.name)
        let made: TailnetIdentity
        do {
            made = try identity(pem, found.name)
        } catch {
            throw TailnetProblem.certificate(String(describing: error))
        }
        guard on, !Task.isCancelled else { return }
        let listener: any TailnetListening
        do {
            listener = try await listen(found, made, endpoint(found.name), machineNetworks)
        } catch {
            throw TailnetProblem.cannotListen(String(describing: error))
        }
        guard on, !Task.isCancelled else {
            await listener.close()
            return
        }
        serving = (found.name, listener, made.notValidAfter)
        Self.logger.notice("osmates-remoted serves \(TailnetListener.origin(found.name), privacy: .public)")
        await report(.serving(found.name))
        await push?.follow(passkeys, serving: found.name)
        await cloud?.tailnet(found, made)
        renewing?.cancel()
        renewing = Task { await self.keepRenewing() }
    }

    // A certificate Tailscale renewed serves from a new listener; the pages' sessions stay.
    private func keepRenewing() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: timing.renew)
            guard !Task.isCancelled, let current = serving else { return }
            do {
                let found = try await source.status()
                let pem = try await source.certificate(for: found.name)
                let made = try identity(pem, found.name)
                guard made.notValidAfter > current.notValidAfter || found.name != current.name else { continue }
                await current.listener.close()
                serving = nil
                let listener = try await listen(found, made, endpoint(found.name), machineNetworks)
                serving = (found.name, listener, made.notValidAfter)
                await report(.serving(found.name))
                await push?.follow(passkeys, serving: found.name)
                await cloud?.tailnet(found, made)
            } catch {
                Self.logger.error(
                    "The tailnet certificate wasn't renewed: \(String(describing: error), privacy: .public)")
                if serving == nil, on {
                    starting = Task { await self.keepStarting() }
                    return
                }
            }
        }
    }

    private func report(_ state: TailnetState) async {
        guard reported != state else { return }
        reported = state
        try? await service.reportTailnet(state)
    }
}
