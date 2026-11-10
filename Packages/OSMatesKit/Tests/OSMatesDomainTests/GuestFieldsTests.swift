import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// Every path GuestFields names is a string in what osmatesd encodes, so a renamed field fails here (ADR-0102).
@Suite struct GuestFieldsTests {
    private static func strings(at path: GuestPath, in json: Any, at steps: [String] = []) -> [String] {
        switch json {
        case let object as [String: Any]:
            object.flatMap { key, value in strings(at: path, in: value, at: steps + [key]) }
        case let array as [Any]:
            array.enumerated().flatMap { index, value in strings(at: path, in: value, at: steps + [String(index)]) }
        case let text as String:
            path.matches(steps) ? [text] : []
        default:
            []
        }
    }

    private static func json(_ value: some Encodable) throws -> Any {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try JSONSerialization.jsonObject(with: encoder.encode(value))
    }

    @Test func everyPathNamesAField() throws {
        let state = HostileGuest.workerState()
        let machine = HostileGuest.configuration()
        let info = MachineInfo(
            status: VirtualMachineStatus(id: machine.id, name: "vm", state: .running), configuration: machine,
            agent: state.agentStatus, snapshots: [HostileGuest.snapshot(of: machine)], clipboard: state.clipboardStatus,
            shares: state.shares, forwards: state.forwards, rosetta: HostileGuest.rosetta, egress: HostileGuest.egress)
        let encoded = try Self.json(info)
        let otherChannels: Set<GuestPath> = [
            "clipboard.channel.locked.user", "clipboard.channel.unavailable.reason", "clipboard.channel.failed.reason",
        ]
        for path in GuestFields.machineInfo where !otherChannels.contains(path) {
            #expect(!Self.strings(at: path, in: encoded).isEmpty, "\(path)")
        }
        // The channel's other states, which one info cannot hold at once.
        for channel in [ClipboardChannel.locked(user: "u"), .unavailable("r"), .failed("r")] {
            let other = try Self.json(
                MachineInfo(status: info.status, clipboard: ClipboardStatus(sharing: .both, channel: channel)))
            #expect(GuestFields.machineInfo.contains { !Self.strings(at: $0, in: other).isEmpty }, "\(channel)")
        }
        for path in GuestFields.guestInfo {
            #expect(!Self.strings(at: path, in: try Self.json(state.agentStatus.guest)).isEmpty, "\(path)")
        }
        for path in GuestFields.readiness {
            #expect(!Self.strings(at: path, in: try Self.json(state.agentStatus.readiness)).isEmpty, "\(path)")
        }
        for path in GuestFields.configuration {
            #expect(!Self.strings(at: path, in: try Self.json(machine)).isEmpty, "\(path)")
        }
        for path in GuestFields.snapshot {
            #expect(!Self.strings(at: path, in: try Self.json(HostileGuest.snapshot(of: machine))).isEmpty, "\(path)")
        }
    }

    // vm_snapshots lists details around each record, and vm_revert names the snapshot it saved first.
    @Test func snapshotPathsNameTheirFieldWhereTheToolsPutThem() throws {
        let record = HostileGuest.snapshot()
        let details = try Self.json([SnapshotDetails(record: record, reclaimableBytes: nil, hasScreen: false)])
        let revert = try Self.json(
            RevertResult(
                status: VirtualMachineStatus(id: VirtualMachineID(), name: "vm", state: .stopped), savedBefore: record))
        for path in GuestFields.under("*.record", GuestFields.snapshot) {
            #expect(Self.strings(at: path, in: details) == [HostileGuest.hostile], "\(path)")
        }
        for path in GuestFields.under("savedBefore", GuestFields.snapshot) {
            #expect(Self.strings(at: path, in: revert) == [HostileGuest.hostile], "\(path)")
        }
    }

    @Test func everyEventPathNamesAField() throws {
        let words = HostileGuest.hostile
        let kinds: [VirtualMachineEvent.Kind] = [
            .agentConnected(agent: words), .agentUpdating(from: words, to: "0.2.0 (aaaaaaaa)"),
            .agentUpdateFailed(reason: words), .signedIn(user: words),
            .partitionGrown(volume: words, size: 1, free: 1), .partitionGrowthWaits(reason: words),
            .partitionGrowthFailed(reason: words, retries: true),
            .clockChanged(.drifted(offset: .milliseconds(1), reason: "it could not be set", setError: words)),
            .forwardRefused(forward: "8080", reason: words), .sharesMounted(root: words, remounted: false),
            .sharesNotMounted(reason: words), .shareReplayOff(reason: words), .workspaceKept(reason: words),
            .workspaceForgotten(reason: words), .stopCodeShown(WindowsStopCode(name: words, code: 0x19)),
            .guestKernelFault(GuestKernelFault(kind: .panic, message: words)),
            .windowsDriversInstalled(
                WindowsDriverReport(
                    WindowsDriverPass(set: "0123456789abcdef", name: "set", snapshot: UUID(), snapshotName: "Before"),
                    results: [WindowsDriverResult(item: .netkvm, outcome: .failed, exitCode: 5, output: words)])),
            .windowsDriversNotInstalled(reason: words, retries: true),
            .rosettaNotRegistered(reason: words),
            .guestRequest(action: "revert", snapshot: words, outcome: "reverted"),
            .egressBlocked(EgressBlock(destination: words, port: 443, transport: .tcp, reason: .noRule)),
            .screenKeptOn(account: words), .screenNotKeptOn(reason: words),
            .returnPathsChanged(
                ReturnPathReport(
                    moment: .stop,
                    changes: [
                        ReturnPathChange(
                            share: "repo", folder: "/r", path: words, kind: .changed, groups: [.hooks], now: words,
                            before: words)
                    ])),
        ]
        let encoded = try kinds.map {
            try Self.json(VirtualMachineEvent(sequence: 1, machine: VirtualMachineID(), name: "vm", kind: $0))
        }
        for path in GuestFields.event {
            #expect(encoded.contains { !Self.strings(at: path, in: $0).isEmpty }, "\(path)")
        }
        for (kind, json) in zip(kinds, encoded) {
            #expect(GuestFields.event.contains { !Self.strings(at: $0, in: json).isEmpty }, "\(kind)")
            #expect(kind.text.quotesGuest, "\(kind)")
        }
    }

    // A snapshot a program in the guest took names itself and its account from the guest (ADR-0131).
    @Test func aGuestSnapshotsNameIsMarked() throws {
        let hardware = MachineHardware(cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, display: nil)
        let guest = SnapshotRecord(
            name: "guest name", includesMemory: false, origin: .guest(account: "guest account"), hardware: hardware)
        let saved = SnapshotRecord(
            name: "Before", includesMemory: false, origin: .beforeGuestRevert(target: "guest target"),
            hardware: hardware)
        let person = SnapshotRecord(name: "person", includesMemory: false, hardware: hardware)
        let marked = { (record: SnapshotRecord) throws -> Set<String> in
            let json = try Self.json(record)
            return Set(GuestFields.snapshotFields(of: record).flatMap { Self.strings(at: $0, in: json) })
        }
        #expect(try marked(guest) == ["guest name", "guest account"])
        #expect(try marked(saved) == ["Before", "guest target"])
        #expect(try marked(person).isEmpty)
    }
}
