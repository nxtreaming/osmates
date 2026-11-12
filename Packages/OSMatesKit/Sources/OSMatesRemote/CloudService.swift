import Foundation
import OSMatesApplication
import OSMatesDomain
import os

// Cloud Clients while the person has them on: the listener on 127.0.0.1:7333 under the certificate the tailnet page
// got, the funnel that forwards port 8443 of the name to it, and its MCP sessions. Turning them off closes the listener
// and removes the funnel OSMates added, and only that (ADR-0194).
public actor CloudService: RemoteSessionHolder {
    public typealias Listen = @Sendable (TailnetIdentity, CloudEndpoint) async throws -> any RemoteListener

    public struct Timing: Sendable {
        // A failed start is tried again after this, for the person turning Funnel on in the tailnet's policy.
        public var retry: Duration

        public init(retry: Duration = .seconds(60)) {
            self.retry = retry
        }
    }

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "remote")

    private let funnel: any FunnelControl
    private let service: any CloudClientHelperService
    private let macName: String
    private let makeMCP: @Sendable (TailnetName) -> any CloudMCPEndpoint
    private let listen: Listen
    private let timing: Timing
    private var on = false
    private var record: FunnelRecord?
    private var grants: Set<CloudGrantID> = []
    // What the tailnet page serves now: the name and the certificate this listener serves too.
    private var found: (TailnetSelf, TailnetIdentity)?
    // Counts what the tailnet page told, so a start that awaited across a change starts again with the new one.
    private var told = 0
    private var mcp: (name: TailnetName, endpoint: any CloudMCPEndpoint)?
    private var listener: (any RemoteListener)?
    private var serving: TailnetName?
    private var starting: Task<Void, Never>?
    // The start that off cancelled, which may still be adding the funnel.
    private var stopped: Task<Void, Never>?
    private var removing: Task<Void, Never>?
    private var reported: CloudState?

    public init(
        funnel: any FunnelControl, service: any CloudClientHelperService, macName: String,
        makeMCP: @escaping @Sendable (TailnetName) -> any CloudMCPEndpoint, listen: @escaping Listen,
        timing: Timing = Timing()
    ) {
        self.funnel = funnel
        self.service = service
        self.macName = macName
        self.makeMCP = makeMCP
        self.listen = listen
        self.timing = timing
    }

    public var isOn: Bool { on }

    public var name: TailnetName? { serving }

    public func follow(_ state: RemoteHelperState) async {
        record = state.cloud.funnel
        grants = state.cloud.grants
        await mcp?.endpoint.keepGrants(grants)
        if state.settings.cloudClients {
            on = true
            if serving == nil {
                beginStarting()
            }
            return
        }
        if on {
            on = false
            stopped = starting
            starting?.cancel()
            starting = nil
            await closeListener()
            await closeAll()
            await report(.off)
        }
        if let record, removing == nil {
            removing = Task { [stopped] in
                await stopped?.value
                await self.remove(record)
            }
        }
    }

    // The tailnet page serves `found` under `identity` now, a renewed certificate included; nil once it stopped.
    public func tailnet(_ found: TailnetSelf?, _ identity: TailnetIdentity?) async {
        if let found, let identity {
            self.found = (found, identity)
        } else {
            self.found = nil
        }
        told += 1
        guard on else { return }
        if serving != nil {
            await closeListener()
        }
        beginStarting()
    }

    // Cloud Clients wait for the tailnet page, and say why it doesn't serve.
    public func tailnetFailed(_ problem: TailnetProblem) async {
        guard on, serving == nil else { return }
        await report(.failed(.tailnet(problem)))
    }

    // Only the listener: the funnel stays while the setting is on, for the next helper.
    public func close() async {
        starting?.cancel()
        starting = nil
        await closeListener()
    }

    private func closeListener() async {
        await listener?.close()
        listener = nil
        serving = nil
    }

    // After the start off cancelled and any removal, so an add and a removal of the funnel never overlap.
    private func beginStarting() {
        guard starting == nil else { return }
        starting = Task { [stopped, removing] in
            await stopped?.value
            await removing?.value
            await self.keepStarting()
        }
    }

    private func keepStarting() async {
        while on, serving == nil, !Task.isCancelled {
            guard let (found, identity) = found else {
                await report(.starting)
                if self.found == nil { break }
                continue
            }
            do throws(CloudProblem) {
                try await start(found, identity, told: told)
                continue
            } catch {
                Self.logger.error("Cloud Clients don't serve: \(error.reason, privacy: .public)")
                await report(.failed(error))
            }
            try? await Task.sleep(for: timing.retry)
        }
        // A cancelled start's place may already be a new one's.
        if !Task.isCancelled {
            starting = nil
        }
    }

    // The listener first, then osmatesd's record of the funnel, then the funnel, so nothing public points at a port
    // that doesn't listen and a crash in between still has the funnel removed later.
    private func start(_ found: TailnetSelf, _ identity: TailnetIdentity, told: Int) async throws(CloudProblem) {
        guard try await funnel.allowsFunnel() else { throw .funnelOff }
        let wanted = FunnelRecord(name: found.name)
        let port = try await funnel.port(wanted.port, of: found.name)
        if let port, !port.isOSMates(wanted) {
            throw .portInUse(port.description)
        }
        let endpoint = endpoint(for: found.name)
        let opened: any RemoteListener
        do {
            opened = try await listen(
                identity, CloudEndpoint(site: found.name, macName: macName, mcp: endpoint, service: service))
        } catch {
            throw .cannotListen(String(describing: error))
        }
        guard on, !Task.isCancelled, told == self.told else {
            await opened.close()
            return
        }
        do {
            try await service.recordFunnel(wanted)
            if port?.funnel != true {
                guard on, !Task.isCancelled, told == self.told else {
                    await opened.close()
                    return
                }
                try await funnel.add(wanted)
            }
        } catch {
            await opened.close()
            throw error as? CloudProblem ?? .funnel("osmatesd didn't keep the funnel's record")
        }
        // The funnel stays for the next start, as it does while the tailnet page is down, or for the removal that waits
        // for this start after off.
        guard on, !Task.isCancelled, told == self.told else {
            await opened.close()
            return
        }
        listener = opened
        serving = found.name
        Self.logger.notice("Cloud Clients serve \(CloudListener.resource(found.name), privacy: .public)")
        await report(.serving(found.name))
    }

    // The MCP endpoint lives as long as the name: a renewed certificate keeps its sessions.
    private func endpoint(for name: TailnetName) -> any CloudMCPEndpoint {
        if let mcp, mcp.name == name { return mcp.endpoint }
        let made = makeMCP(name)
        if let old = mcp?.endpoint {
            Task { await old.closeAll() }
        }
        mcp = (name, made)
        return made
    }

    // Only a forward that is still OSMates' own goes; one the person changed meanwhile stays. osmatesd's record goes
    // either way, and the helper exits once nothing else is on.
    private func remove(_ record: FunnelRecord) async {
        defer { removing = nil }
        do throws(CloudProblem) {
            if let port = try await funnel.port(record.port, of: record.name), port.isOSMates(record) {
                try await funnel.remove(record)
                Self.logger.notice("The funnel on port \(record.port, privacy: .public) is removed")
            }
        } catch .tailnet(.noTailscale) {
            // Without Tailscale there is no funnel left to remove.
        } catch {
            Self.logger.error("The funnel wasn't removed: \(error.reason, privacy: .public)")
            return
        }
        try? await service.recordFunnel(nil)
    }

    private func report(_ state: CloudState) async {
        guard reported != state else { return }
        reported = state
        try? await service.reportCloud(state)
    }

    // MARK: - Sessions held for the helper

    public func keep(open: Set<RemoteSessionID>, detached: [RemoteDetachedSession], sequence: UInt64) async {
        await mcp?.endpoint.keep(open: open, detached: detached, sequence: sequence)
    }

    public func sweep() async {
        await mcp?.endpoint.sweep()
    }

    public func drain() async -> [RemoteDetachedSession] {
        await mcp?.endpoint.drain() ?? []
    }

    public func closeAll() async {
        await mcp?.endpoint.closeAll()
        mcp = nil
    }
}
