import Foundation
import OSMatesDomain
import Testing

@Suite struct VirtualMachineEventTests {
    // Lifecycle, leases, workspaces and the guest's network, its egress included, reach the audit trail; the screen,
    // the agent's chatter and the disks' housekeeping do not (ADR-0098 point 2, ADR-0086 decision 16).
    @Test func auditsLifecycleLeasesWorkspacesAndNetworkOnly() {
        let audited: [VirtualMachineEvent.Kind] = [
            .state(.running, detail: nil), .created, .deleted, .creationStarted, .restarted(inARow: 2),
            .suspensionDiscarded, .controlStarted(holder: "claude"), .controlEnded(holder: "claude", reason: .released),
            .personTookControl, .keptCloneUnseen, .workspacePushed(folder: "/Users/me/p", guestPath: "/home/p"),
            .workspaceKept(reason: "stopped"), .workspaceForgotten(reason: "deleted"), .networkChanged(.connected),
            .notStartedAtLogin(Explanation(problem: "p")), .notStartedWhenReady(Explanation(problem: "p")),
            .egressBlocked(Self.refused),
            .egressChanged(EgressChange(mode: .blocked)),
        ]
        for kind in audited {
            #expect(kind.audited != nil, "\(kind)")
        }
        let left: [VirtualMachineEvent.Kind] = [
            .agentConnected(agent: "1.0"), .loginScreen, .signedIn(user: "me"), .locked, .snapshotsChanged,
            .settingsChanged, .diskCounted(extents: 3), .forwardRefused(forward: "8080", reason: "x"),
            .sharesMounted(root: "/mnt", remounted: false), .agentLost, .memoryOverBudget(Self.overMemory),
            .memoryWithinBudget(Self.backMemory), .watchdogRestarting(count: 1),
            .watchdogLeftStopped(Explanation(problem: "p")), .watchdogRefused(Explanation(problem: "p")),
        ]
        for kind in left {
            #expect(kind.audited == nil, "\(kind)")
        }
        // The microphone's settled states say when a machine listened; a sound problem is not a decision (ADR-0099).
        let microphone = VirtualMachineEvent.Kind.microphone(.live).audited
        #expect(microphone?.op == "microphone" && microphone?.detail["state"] == "live")
        #expect(VirtualMachineEvent.Kind.soundUnavailable(reason: "no device").audited == nil)
        #expect(VirtualMachineEvent.Kind.state(.failed, detail: "a\nb").audited?.detail["detail"] == "a\\nb")
        #expect(VirtualMachineEvent.Kind.controlEnded(holder: "c", reason: .released).audited?.op == "controlEnded")
        let network = VirtualMachineEvent.Kind.networkChanged(.isolated(reason: "no route")).audited
        #expect(network?.op == "networkChanged" && network?.detail["network"] == "no internet: no route")
        let refused: [String: AuditValue] = [
            "destination": "example.org", "reason": "no_rule", "count": 3, "port": 443,
        ]
        let blocked = VirtualMachineEvent.Kind.egressBlocked(Self.refused).audited
        #expect(blocked?.op == "egressBlocked" && blocked?.detail == refused)
        let change: [String: AuditValue] = ["mode": "allowlist", "restartNeeded": true, "path": "direct"]
        let changed = VirtualMachineEvent.Kind.egressChanged(
            EgressChange(mode: .allowlist, path: .direct, restartNeeded: true)
        ).audited
        #expect(changed?.op == "egressChanged" && changed?.detail == change)
    }

    static let refused = EgressBlock(destination: "example.org", port: 443, reason: .noRule, count: 3)

    static let overMemory = MachineMemory(
        footprint: 600 << 20, peak: 600 << 20, budget: MachineMemoryTests.virtualization, isOverBudget: true)
    static let backMemory = MachineMemory(
        footprint: 100 << 20, peak: 600 << 20, budget: MachineMemoryTests.virtualization, isOverBudget: false)

    // ADR-0149: the worker's memory events say what MachineMemory says, and recordings leave them out.
    @Test(arguments: [MachineMemoryTests.engine, MachineMemoryTests.virtualization])
    func memoryEvents(_ budget: MemoryBudget) {
        let over = MachineMemory(
            footprint: budget.bytes + (100 << 20), peak: budget.bytes + (100 << 20), budget: budget, isOverBudget: true)
        let back = MachineMemory(footprint: 100 << 20, peak: over.peak, budget: budget, isOverBudget: false)
        let kinds: [VirtualMachineEvent.Kind] = [.memoryOverBudget(over), .memoryWithinBudget(back)]
        #expect(kinds.map(\.description) == [over.eventText, back.eventText])
        #expect(kinds.allSatisfy { $0.audited == nil && !$0.concernsRecordings })
    }

    // ADR-0111: the worker's answer to whether it can suspend the machine now reaches osmatesd's listing.
    @Test func saysWhetherTheMachineCanBeSuspended() throws {
        let event = VirtualMachineEvent(
            sequence: 3, machine: VirtualMachineID(), name: "dev", date: Date(timeIntervalSince1970: 1_790_000_000),
            kind: .suspendable(true))
        #expect(try JSONDecoder().decode(VirtualMachineEvent.self, from: JSONEncoder().encode(event)) == event)
        #expect(VirtualMachineEvent.Kind.suspendable(true).description == "the machine can be suspended now")
        #expect(VirtualMachineEvent.Kind.suspendable(false).description == "the machine cannot be suspended now")
        let audited = VirtualMachineEvent.Kind.suspendable(false).audited
        #expect(audited?.op == "suspendable" && audited?.detail["can"] == AuditValue(false))
    }

    // ADR-0193 point 7: the pages a Linux guest's 3D driver needs from the machine's next start, kept out of the audit
    // trail.
    @Test func saysWhichPagesTheGuestsDriverNeeds() throws {
        for fourKiB in [true, false] {
            let event = VirtualMachineEvent(
                sequence: 4, machine: VirtualMachineID(), name: "debian",
                date: Date(timeIntervalSince1970: 1_790_000_000), kind: .gpuPages(fourKiB: fourKiB))
            #expect(try JSONDecoder().decode(VirtualMachineEvent.self, from: JSONEncoder().encode(event)) == event)
            #expect(event.kind.audited == nil)
        }
        #expect(
            String(decoding: try JSONEncoder().encode(VirtualMachineEvent.Kind.gpuPages(fourKiB: true)), as: UTF8.self)
                == #"{"gpuPages":{"fourKiB":true}}"#)
        #expect(
            VirtualMachineEvent.Kind.gpuPages(fourKiB: true).description
                == "its 3D driver places the GPU's memory on 4 KiB pages, which the machine gets from its next start, "
                + "and Vulkan on the Mac's GPU with them")
        #expect(
            VirtualMachineEvent.Kind.gpuPages(fourKiB: false).description
                == "its 3D driver keeps to the Mac's 16 KiB pages, which the machine gets again from its next start")
    }

    // ADR-0134: a start without Rosetta names Apple's command only where it helps; the guest's reason is a guest piece,
    // and none of them reaches the audit trail.
    @Test func rosettaEvents() throws {
        let notInstalled = VirtualMachineEvent.Kind.rosettaUnavailable(.notInstalled)
        #expect(
            notInstalled.description
                == "started without Rosetta: Rosetta for Linux isn't installed on this Mac")
        #expect(
            VirtualMachineEvent.Kind.rosettaUnavailable(.notSupported).description
                == "started without Rosetta: this Mac doesn't support Rosetta for Linux")
        #expect(
            VirtualMachineEvent.Kind.rosettaRegistered(byGuest: false).description
                == "the guest runs x86_64 Linux programs through Rosetta")
        #expect(
            VirtualMachineEvent.Kind.rosettaRegistered(byGuest: true).description
                == "the guest runs x86_64 Linux programs through its own entry for Rosetta")
        let failed = VirtualMachineEvent.Kind.rosettaNotRegistered(reason: "no virtiofs")
        #expect(failed.text.pieces == [.host("the guest did not set up Rosetta: "), .guest("no virtiofs")])
        #expect(failed.description == "the guest did not set up Rosetta: no virtiofs")
        for kind in [notInstalled, .rosettaRegistered(byGuest: false), failed] {
            #expect(kind.audited == nil, "\(kind)")
            let event = VirtualMachineEvent(
                sequence: 5, machine: VirtualMachineID(), name: "dev", date: Date(timeIntervalSince1970: 1_790_000_000),
                kind: kind)
            #expect(try JSONDecoder().decode(VirtualMachineEvent.self, from: JSONEncoder().encode(event)) == event)
        }
        #expect(GuestFields.event.contains("kind.rosettaNotRegistered.reason"))
        #expect(GuestFields.machineInfo.contains("rosetta.guest.failed.reason"))
    }

    // ADR-0123 point 10: a machine left out of the person's login, with why, which the audit trail keeps.
    @Test func saysWhyAMachineDidNotStartAtLogin() throws {
        let explanation = Explanation(
            problem: "Starting dev at login would leave the Mac less than 4 GiB of memory.",
            suggestion: "Start it later.",
            actions: [.start(machine: "dev", withoutNetwork: false, queue: false)], kind: .temporary)
        let event = VirtualMachineEvent(
            sequence: 4, machine: VirtualMachineID(), name: "dev", date: Date(timeIntervalSince1970: 1_790_000_000),
            kind: .notStartedAtLogin(explanation))
        #expect(try JSONDecoder().decode(VirtualMachineEvent.self, from: JSONEncoder().encode(event)) == event)
        #expect(
            event.kind.description
                == "not started at login: Starting dev at login would leave the Mac less than 4 GiB of memory. "
                + "Start it later.")
        let audited = event.kind.audited
        #expect(audited?.op == "notStartedAtLogin")
        #expect(audited?.detail["reason"] == AuditValue(explanation.description))
    }

    // ADR-0233: a start osmatesd could not make once a creation ended, with why, which the audit trail keeps.
    @Test func saysWhyAMachineDidNotStartOnceMade() throws {
        let explanation = Explanation(problem: "There isn’t enough room on Macintosh HD.", suggestion: "Free some.")
        let event = VirtualMachineEvent(
            sequence: 4, machine: VirtualMachineID(), name: "dev", date: Date(timeIntervalSince1970: 1_790_000_000),
            kind: .notStartedWhenReady(explanation))
        #expect(try JSONDecoder().decode(VirtualMachineEvent.self, from: JSONEncoder().encode(event)) == event)
        #expect(
            event.kind.description == "not started once created: There isn’t enough room on Macintosh HD. Free some.")
        #expect(event.kind.audited?.op == "notStartedWhenReady")
        #expect(event.kind.audited?.detail["reason"] == AuditValue(explanation.description))
    }

    // ADR-0114: a pass names its set and the snapshot that undoes it; a failed tool's output stays the guest's words.
    @Test func saysWhatTheDriverPassDidWithTheGuestsWordsApart() throws {
        let pass = WindowsDriverPass(
            set: "0123456789abcdef", name: "virtio-win 0.1.302 and WinFsp 2.1", snapshot: UUID(), snapshotName: "Before"
        )
        let installing = VirtualMachineEvent.Kind.windowsDriversInstalling(set: pass.name, snapshot: "Before")
        #expect(
            installing.description
                == "installing Windows drivers virtio-win 0.1.302 and WinFsp 2.1 after snapshot \"Before\"")
        #expect(installing.audited?.op == "windowsDriversInstalling")
        let report = WindowsDriverReport(
            pass,
            results: [
                WindowsDriverResult(item: .viogpudo, outcome: .installed, exitCode: 0),
                WindowsDriverResult(item: .netkvm, outcome: .failed, exitCode: 5, output: "Access is denied."),
                WindowsDriverResult(item: .service, outcome: .started),
            ], displayDidNotStart: true)
        let installed = VirtualMachineEvent.Kind.windowsDriversInstalled(report)
        #expect(
            installed.description
                == "Windows drivers virtio-win 0.1.302 and WinFsp 2.1: viogpudo installed, netkvm failed with 5 "
                + "(Access is denied.), VirtIO-FS service started. Windows shows its basic display: the display "
                + "driver did not start. Snapshot \"Before\" undoes the change.")
        #expect(installed.text.pieces.contains(.guest("Access is denied.")))
        #expect(installed.text.pieces.filter { if case .guest = $0 { true } else { false } }.count == 1)
        #expect(
            installed.audited?.detail["results"]
                == AuditValue("viogpudo installed, netkvm failed with 5, VirtIO-FS service started"))
        let event = VirtualMachineEvent(sequence: 1, machine: VirtualMachineID(), name: "win", kind: installed)
        #expect(try JSONDecoder().decode(VirtualMachineEvent.self, from: JSONEncoder().encode(event)) == event)
        let notInstalled = VirtualMachineEvent.Kind.windowsDriversNotInstalled(
            reason: "the machine stopped", retries: true)
        #expect(
            notInstalled.description
                == "Windows drivers not installed: the machine stopped; the next cold start tries again")
        #expect(notInstalled.audited == nil)
        #expect(
            GuestFields.isGuest(
                ["kind", "windowsDriversInstalled", "report", "results", "1", "output"], in: GuestFields.event))
    }

    @Test func saysTheDisplayFellBackAndRecovered() {
        let fell = VirtualMachineEvent.Kind.displayFellBack(
            reason: "the virtio GPU's driver did not start in this boot")
        #expect(
            fell.description
                == "the display fell back to the firmware framebuffer: the virtio GPU's driver did not start in this boot"
        )
        #expect(VirtualMachineEvent.Kind.displayRecovered.description == "the display shows the virtio GPU again")
        #expect(fell.audited == nil && VirtualMachineEvent.Kind.displayRecovered.audited == nil)
    }

    // ADR-0158: what the watchdog did, as `vm events` shows it; the trail has osmatesd's calls instead.
    @Test func saysWhatTheWatchdogDid() throws {
        let restarting = VirtualMachineEvent.Kind.watchdogRestarting(count: 2)
        #expect(
            restarting.description
                == "its guest agent did not answer for 3 minutes, so its watchdog restarts it: restart 2 of 3 in an "
                + "hour")
        let explanation = Watchdog.leftStopped(name: "server")
        let left = VirtualMachineEvent.Kind.watchdogLeftStopped(explanation)
        #expect(left.description == "its watchdog left it stopped: \(explanation)")
        let event = VirtualMachineEvent(sequence: 1, machine: VirtualMachineID(), name: "server", kind: left)
        #expect(try JSONDecoder().decode(VirtualMachineEvent.self, from: JSONEncoder().encode(event)) == event)
        let refused = VirtualMachineEvent.Kind.watchdogRefused(Explanation(problem: "OSMates is updating."))
        #expect(
            refused.description
                == "its guest agent did not answer for 3 minutes; its watchdog could not act and tries again in 3 "
                + "minutes: OSMates is updating.")
        #expect(refused.encodedCase == .watchdogRefused)
    }
}
