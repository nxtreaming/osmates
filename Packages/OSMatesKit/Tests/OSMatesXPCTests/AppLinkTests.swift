import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import Testing

@testable import OSMatesXPC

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
