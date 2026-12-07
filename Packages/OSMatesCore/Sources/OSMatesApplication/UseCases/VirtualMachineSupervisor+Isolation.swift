import Foundation
import OSMatesDomain

// What a machine reaches past its own disks, and the person's switch that cuts it (ADR-0243).
extension VirtualMachineSupervisor {
    func reach(of configuration: MachineConfiguration, credentials: [CredentialSummary]?) async -> MachineReach {
        let granted = (credentials ?? []).filter { $0.grants.contains(where: \.active) }.map(\.name)
        let agents = await access?.agents(reaching: MachineFacts(configuration)) ?? []
        return MachineReach(configuration, usbDevices: configuration.usbDevices, credentials: granted, agents: agents)
    }

    // The network first, so the guest reaches nothing out while the rest goes (ADR-0243).
    public func isolate(_ name: String, network: IsolationNetwork) async throws -> IsolationReport {
        let (found, record) = try await lookUp(name)
        guard let found else {
            if let record {
                throw ServiceError.invalidInput(
                    "\(record.status.name) runs from a spec file; only machines in the library are isolated.")
            }
            throw ServiceError.noSuchMachine(name)
        }
        try Self.refuseTemplate(found)
        let id = found.id.description
        let policy = try await egressPolicy(of: id)
        if network == .keepAllowlist, policy.mode == .open {
            throw ServiceError.invalidInput(
                IsolationError.noAllowlist(machine: found.name, mode: policy.mode).description)
        }
        var outcomes: [PartOutcome] = []
        if network == .blocked, policy.mode != .blocked {
            await cut(.network, into: &outcomes) {
                try await changeInTurn(.egress(.mode(.blocked)), of: id).egress?.applied?.restartNeeded == true
            }
        }
        let forwards = (found.forwards ?? []).map(\.key)
        if !forwards.isEmpty {
            await cut(.forwards, into: &outcomes) {
                _ = try await changeForwards(of: id, adding: [], removing: forwards)
                return false
            }
        }
        for device in found.usbDevices ?? [] {
            let selector = USBDeviceSelector(
                vendorID: device.vendorID, productID: device.productID, serial: device.serial)
            await cut(.usbDevices, into: &outcomes) {
                _ = try await detachUSB(selector, from: id)
                return false
            }
        }
        if ClipboardSharing.sharesWithTheMac(found.operatingSystem), found.clipboard != .off {
            await cut(.clipboard, into: &outcomes) {
                _ = try await changeInTurn(.clipboard(.off), of: id)
                return false
            }
        }
        if DragAndDrop.takesFiles(found.operatingSystem), found.dragAndDrop != false {
            await cut(.dragAndDrop, into: &outcomes) {
                _ = try await changeInTurn(.dragAndDrop(false), of: id)
                return false
            }
        }
        for share in found.shares {
            await cut(.shares, into: &outcomes) {
                _ = try await changeInTurn(.unshare(name: share.name), of: id)
                return false
            }
        }
        var report = IsolationReport(machine: found.name, reach: MachineReach())
        report.failed = outcomes.compactMap { outcome in
            outcome.failure.map { IsolationReport.Failure(part: outcome.part, reason: $0) }
        }
        // A part with several items, such as two shares, is cut only when every one went.
        let failed = Set(report.failed.map(\.part))
        for outcome in outcomes where outcome.failure == nil && !failed.contains(outcome.part) {
            if outcome.restartNeeded {
                if !report.restartNeeded.contains(outcome.part) { report.restartNeeded.append(outcome.part) }
            } else if !report.cut.contains(outcome.part) {
                report.cut.append(outcome.part)
            }
        }
        report.reach = try await info(of: id).reach ?? MachineReach()
        return report
    }

    struct PartOutcome {
        var part: IsolationPart
        var restartNeeded = false
        var failure: String?
    }

    // `body` says whether the part goes only once OSMates restarts the machine.
    private func cut(_ part: IsolationPart, into outcomes: inout [PartOutcome], _ body: () async throws -> Bool) async {
        do {
            outcomes.append(PartOutcome(part: part, restartNeeded: try await body()))
        } catch {
            outcomes.append(PartOutcome(part: part, failure: ServiceError.text(of: error).description))
        }
    }
}
