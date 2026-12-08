import Foundation
import OSMatesDomain

// osmatesd's shared networks follow the Mac's internet route as a run's own network does: one that names no interface
// is made again for a new uplink, on its subnet, so its machines keep their addresses (ADR-0078, amended 2026-12-08).
extension VirtualMachineSupervisor {
    // Until the task ends. `uplink` is read when the runner reads it; one move runs at a time.
    public func followUplink(
        reading uplink: @escaping @Sendable () -> NetworkUplink, log: @escaping @Sendable (String) -> Void = { _ in }
    ) async {
        await HostPathReads.run(
            hostNetwork: hostNetwork, settle: timing.uplinkSettle, poll: timing.uplinkPoll, clock: timing.clock
        ) {
            await moveNetworks(to: uplink(), log: log)
            return true
        }
    }

    func moveNetworks(to uplink: NetworkUplink, log: @escaping @Sendable (String) -> Void = { _ in }) async {
        for name in await networks.networks(notMadeFor: uplink) {
            await move(name, to: uplink, log: log)
        }
    }

    // The machines on it leave it, vmnet makes it again, and each joins the new network under a new lease, as after a
    // restart of osmatesd (ADR-0010) but on the same subnet. A machine whose worker does not answer within
    // `quickAnswer` keeps its interface, and vmnet then picks another subnet.
    private func move(_ name: String, to uplink: NetworkUplink, log: @escaping @Sendable (String) -> Void) async {
        let holders = self.holders(of: name)
        let bound = timing.quickAnswer
        log("The Mac's internet route goes through \(uplink) now; making \(name) again for it")
        await withTaskGroup(of: Void.self) { group in
            for holder in holders {
                group.addTask {
                    do {
                        try await self.answered(by: holder.id, call: "leaving its network", within: bound) {
                            try await holder.control.leaveSharedNetwork()
                        }
                    } catch {
                        log("\(holder.name) did not leave \(name): \(ServiceError.text(of: error))")
                    }
                }
            }
        }
        let remake: NetworkRemake
        do {
            // Nothing to make when a create of it is under way, which the leases below wait for.
            remake = try await networks.remake(name, for: uplink) ?? NetworkRemake(keptSubnet: true)
        } catch {
            let failure = await failure(of: error)
            log("\(name) could not be made again: \(failure)")
            for holder in holders {
                let join = SharedNetworkJoin(network: name, uplink: uplink, lease: nil, failure: failure)
                await tell(holder, join, log: log)
            }
            return
        }
        if !remake.keptSubnet {
            log("\(name) is on a new subnet, so its machines take new addresses")
        }
        for holder in self.holders(of: name) {
            let join: SharedNetworkJoin
            do {
                let lease = try await leaseNetwork(of: holder.spec, in: holder.run).sharedNetwork
                join = SharedNetworkJoin(network: name, uplink: uplink, lease: lease, keptSubnet: remake.keptSubnet)
            } catch {
                join = SharedNetworkJoin(network: name, uplink: uplink, lease: nil, failure: await failure(of: error))
            }
            await tell(holder, join, log: log)
        }
    }

    private struct Holder: Sendable {
        let id: VirtualMachineID
        let name: String
        let run: UUID
        let spec: VirtualMachineSpec
        let control: any MachineControl
    }

    private func holders(of network: String) -> [Holder] {
        records.compactMap { id, record in
            guard !record.status.state.isFinal, record.sharedNetwork?.networkName == network,
                let control = record.control
            else { return nil }
            return Holder(id: id, name: record.status.name, run: record.run, spec: record.spec, control: control)
        }
    }

    private func tell(_ holder: Holder, _ join: SharedNetworkJoin, log: @Sendable (String) -> Void) async {
        guard records[holder.id]?.run == holder.run else { return }
        do {
            try await answered(by: holder.id, call: "joining its network", within: timing.quickAnswer) {
                try await holder.control.joinSharedNetwork(join)
            }
        } catch {
            log("\(holder.name) did not join \(join.network) again: \(ServiceError.text(of: error))")
        }
    }

    private func failure(of error: any Error) async -> String {
        guard let setup = error as? NetworkSetupError else { return ServiceError.text(of: error).description }
        var problem = await hostNetwork.explain(setup.problem)
        problem.systemChange = systemChange()
        return problem.description
    }
}
