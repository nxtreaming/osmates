import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import Testing

@testable import OSMatesXPC

// The requests and replies of snapshots and settings (ADR-0079).
@Suite struct SnapshotMessageTests {
    static let hardware = MachineHardware(cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, display: nil)

    func roundTrip<Message: Codable>(_ message: Message) throws -> Message {
        try MessageEnvelope.decode(Message.self, from: MessageEnvelope.encode(message)).body
    }

    @Test func roundTripsTheNewRequests() throws {
        let edit = SnapshotEdit(name: "fresh", isKept: true)
        guard
            case .editSnapshot("dev", "clean", let decoded) = try roundTrip(
                DaemonRequest.editSnapshot(machine: "dev", snapshot: "clean", edit))
        else {
            Issue.record("expected editSnapshot")
            return
        }
        #expect(decoded == edit)
        guard
            case .snapshotScreen("dev", "clean") = try roundTrip(
                DaemonRequest.snapshotScreen(machine: "dev", snapshot: "clean")),
            case .resourceLimits("dev") = try roundTrip(DaemonRequest.resourceLimits(machine: "dev")),
            case .listSnapshots("dev", includingReclaimableBytes: false) = try roundTrip(
                DaemonRequest.listSnapshots(machine: "dev", includingReclaimableBytes: false)),
            case .listSnapshots("dev", includingReclaimableBytes: true) = try roundTrip(
                DaemonRequest.listSnapshots(machine: "dev", includingReclaimableBytes: true))
        else {
            Issue.record("expected snapshotScreen, resourceLimits and listSnapshots")
            return
        }
        for change in [MachineSettingChange.network(.shared(name: "lab")), .processorName("Lab CPU")] {
            guard
                case .changeSetting(let decodedChange, "dev") = try roundTrip(
                    DaemonRequest.changeSetting(change, machine: "dev"))
            else {
                Issue.record("expected changeSetting")
                return
            }
            #expect(decodedChange == change)
        }
    }

    // A snapshot's hardware holds an engine machine's processor (ADR-0096).
    @Test func snapshotsCarryTheProcessor() throws {
        var hardware = Self.hardware
        hardware.processor = .standard
        let record = SnapshotRecord(name: "warm", includesMemory: true, hardware: hardware, networkPath: .direct)
        let details = [SnapshotDetails(record: record, reclaimableBytes: nil, hasScreen: false)]
        guard case .snapshots(let decoded) = try roundTrip(DaemonReply.snapshots(details)) else {
            Issue.record("expected snapshots")
            return
        }
        #expect(decoded.first?.record.hardware.processor == .standard)
    }

    @Test func roundTripsTheNewReplies() throws {
        let record = SnapshotRecord(
            name: "Before claude-code", includesMemory: false,
            origin: .agentSession(
                AgentSessionMark(
                    clientKey: "k", clientName: "claude-code",
                    session: .process(MachineOwner(processIdentifier: 1, startedAt: .now)), startedAt: .now)),
            hardware: Self.hardware)
        let details = [
            SnapshotDetails(record: record, reclaimableBytes: 1 << 20, savedStateBytes: nil, hasScreen: true)
        ]
        guard case .snapshots(let decoded) = try roundTrip(DaemonReply.snapshots(details)) else {
            Issue.record("expected snapshots")
            return
        }
        #expect(decoded == details)
        let result = RevertResult(
            status: VirtualMachineStatus(id: VirtualMachineID(), name: "dev", state: .stopped), savedBefore: record)
        guard case .reverted(let reverted) = try roundTrip(DaemonReply.reverted(result)) else {
            Issue.record("expected reverted")
            return
        }
        #expect(reverted == result)
        guard case .screen(let png) = try roundTrip(DaemonReply.screen(Data([1, 2]))), png == Data([1, 2]),
            case .screen(nil) = try roundTrip(DaemonReply.screen(nil))
        else {
            Issue.record("expected a screen")
            return
        }
        let limits = ResourceLimits(
            cpuCounts: 2...12, memorySizes: (4 << 30)...(24 << 30), hostProcessors: 12, hostMemory: 24 << 30)
        guard case .resourceLimits(let decodedLimits) = try roundTrip(DaemonReply.resourceLimits(limits)) else {
            Issue.record("expected resourceLimits")
            return
        }
        #expect(decodedLimits == limits)
    }
}

@Suite struct AppLinkTests {
    let machine = VirtualMachineID()

    @Test func parsesSnapshotsAndSettingsLinks() throws {
        let base = "osmates://machine/\(machine)"
        #expect(AppLink(try #require(URL(string: "\(base)/snapshots")))?.destination == .snapshots)
        #expect(AppLink(try #require(URL(string: "\(base)/settings")))?.destination == .settings(pane: nil))
        #expect(
            AppLink(try #require(URL(string: "\(base)/settings?pane=network")))?.destination
                == .settings(pane: .network))
        #expect(AppLink(try #require(URL(string: "\(base)/snapshots")))?.machine == machine)
    }

    // Machine > Show in Library: the machine alone, which the library only selects (ADR-0155).
    @Test func aMachineAloneSelectsItInTheLibrary() throws {
        let url = try #require(URL(string: "osmates://machine/\(machine)"))
        #expect(AppLink(url) == AppLink(machine: machine, destination: .library))
        #expect(AppLink(machine: machine, destination: .library).url.absoluteString == "osmates://machine/\(machine)")
        #expect(AppLink(try #require(URL(string: "osmates://machine/\(machine)?pane=network"))) == nil)
        #expect(AppLink(try #require(URL(string: "osmates://machine/\(machine)/"))) == nil)
    }

    // Activity and Recordings for one machine (ADR-0107 point 1, ADR-0155).
    @Test func activityAndRecordingsRoundTrip() throws {
        let base = "osmates://machine/\(machine)"
        #expect(AppLink(try #require(URL(string: "\(base)/activity")))?.destination == .activity)
        #expect(AppLink(try #require(URL(string: "\(base)/recordings")))?.destination == .recordings)
        for destination in [AppLink.Destination.activity, .recordings] {
            let link = AppLink(machine: machine, destination: destination)
            #expect(AppLink(link.url) == link)
        }
        #expect(AppLink(machine: machine, destination: .settings(pane: .agents)).url.query == "pane=agents")
    }

    // The machine's Agent window, which opens and starts nothing (ADR-0200).
    @Test func theAgentWindowRoundTrips() throws {
        let link = AppLink(machine: machine, destination: .agent)
        #expect(link.url.absoluteString == "osmates://machine/\(machine)/agent")
        #expect(AppLink(link.url) == link)
        #expect(AppLink(try #require(URL(string: "osmates://machine/\(machine)/agent?prompt=rm"))) == nil)
    }

    @Test(arguments: ["activity?machine=other", "recordings?id=rec-0123456789ab", "activity/extra", "recordings#x"])
    func refusesAQueryOnThem(_ suffix: String) throws {
        #expect(AppLink(try #require(URL(string: "osmates://machine/\(VirtualMachineID())/\(suffix)"))) == nil)
    }

    @Test func buildsWhatItParses() {
        for destination in [
            AppLink.Destination.library, .snapshots, .settings(pane: nil), .activity, .recordings, .agent,
        ]
            + MachineSettingsPane.allCases.map({ .settings(pane: $0) })
        {
            let link = AppLink(machine: machine, destination: destination)
            #expect(AppLink(link.url) == link)
            #expect(link.url.scheme == "osmates" && ApprovalID(url: link.url) == nil)
        }
    }

    @Test(arguments: [
        "osmates://machine/snapshots",
        "osmates://machine/\(VirtualMachineID())/snapshots/extra",
        "osmates://machine/\(VirtualMachineID())/settings?pane=printers",
        "osmates://machine/\(VirtualMachineID())/settings?pane=recording",
        "osmates://machine/\(VirtualMachineID())/settings?pane=network&x=1",
        "osmates://machine/\(VirtualMachineID())/snapshots?delete=all",
        "osmates://library/\(VirtualMachineID())/snapshots",
        "other://machine/\(VirtualMachineID())/snapshots",
        "osmates://dev/screen",
        "osmates://machine/info",
        "osmates://approval/apr-0123456789ab",
        "osmates://machine/\(VirtualMachineID())/undo-agent-session",
        "osmates://machine/\(VirtualMachineID())/revert",
        "osmates://user@machine/\(VirtualMachineID())/snapshots",
        "osmates://machine/\(VirtualMachineID())/snapshots#top",
    ])
    func refusesMalformedLinks(_ text: String) throws {
        #expect(AppLink(try #require(URL(string: text))) == nil)
    }
}
