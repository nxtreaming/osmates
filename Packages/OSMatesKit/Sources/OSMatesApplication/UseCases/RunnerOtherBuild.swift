import Foundation
import OSMatesDomain

// A worker whose rejoin meets an osmatesd of another build keeps its machine: that osmatesd adopts none, lists it from
// the worker's announcements and ends it only through `end`, which asks nothing (ADR-0091 point 4, ADR-0093 point 14).
extension VirtualMachineRunner {
    // True when the machine still runs and osmatesd is of this worker's build again, so that it rejoins.
    func serveOtherBuild(_ daemon: ServiceIdentity) async -> Bool {
        if installation != nil {
            await endInstallation(
                "osmatesd runs OSMates \(daemon.build), which does not take an installation of another build back.")
            return false
        }
        // A machine that stopped meanwhile ends its worker, as once it stops while served.
        endsWorker = true
        guard isAlive, let machine, await machine.isRunning else {
            log("osmatesd runs OSMates \(daemon.build); the machine is not running, so the worker ends.")
            return false
        }
        log("osmatesd runs OSMates \(daemon.build), another build; the worker keeps the machine until it is ended.")
        servesOtherBuild = daemon.build.version
        publish { $0.otherBuild = daemon.build.version }
        do {
            guard let foreignLink else {
                throw ServiceError.invalidInput("This worker has no link to an osmatesd of another build.")
            }
            try await foreignLink.serveAsForeign(
                { await self.announcement() }, isRunning: { await self.isAlive },
                end: { way in try await self.endForOtherBuild(way) })
        } catch {
            log("The worker no longer reaches osmatesd of OSMates \(daemon.build): \(error)")
        }
        servesOtherBuild = nil
        publish { $0.otherBuild = nil }
        guard isAlive else { return false }
        endsWorker = false
        return true
    }

    func announcement() async -> ForeignWorker {
        let spec = assignment?.spec
        return ForeignWorker(
            machine: id, name: spec?.name ?? id.description, pid: worker, version: build?.version ?? "unknown",
            signature: build?.signature ?? AppBuild.unsignedSignature, engineRevision: build?.engine, state: state,
            engine: spec?.boot.engine == .hypervisor,
            memory: spec?.memorySize ?? 0, refusal: await suspendRefusal()?.description)
    }

    // The quit runs once the answer went: a suspend takes as long as the machine's memory.
    func endForOtherBuild(_ way: QuitWay) async throws {
        let name = assignment?.spec.name ?? id.description
        if way != .shutDown, let refusal = await suspendRefusal() {
            throw ServiceError.cannotSuspend(name, reason: refusal.description)
        }
        log("osmatesd of OSMates \(servesOtherBuild ?? "another build") ends the machine: \(way).")
        Task {
            do {
                try await self.quit(way)
            } catch {
                self.log("The end osmatesd asked for failed: \(error)")
            }
        }
    }
}
