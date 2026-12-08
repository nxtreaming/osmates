import Foundation
import OSMatesDomain
import OSMatesPresentation
import Testing

@testable import OSMatesInterface

struct MachineSettingsNetworkWordsTests {
    @Test func notesNameTheMachineInQuotesAndKeepTheRatioForTheHelpTag() {
        #expect(MachineSettingsWords.egressNote(.appliesAtStart, of: "debian") == "Takes effect when “debian” starts.")
        #expect(
            MachineSettingsWords.egressNote(.fullSpeedAfterRestart, of: "debian")
                == "“debian” gets its full speed back when it restarts.")
        let off = MachineSettingsWords.egressNote(.offUntilRestart, of: "debian")
        #expect(off == "Its network is off until OSMates restarts it.")
        #expect(ConfirmationWords.networkRestart(machine: "debian").message.hasPrefix(off), "the question's words")
        #expect(
            MachineSettingsWords.egressNote(.reachesAtStart(.none), of: "debian")
                == "When it starts: It reaches none of this Mac’s services.")
        for note: MachineSettingsModel.EgressNote in [.relayed(now: true), .relayed(now: false)] {
            #expect(!MachineSettingsWords.egressNote(note, of: "debian").contains("sixth"), "the ratio is the help's")
        }
        #expect(ConfirmationWords.relaySpeed(machine: "debian").contains("sixth"))
    }

    // The detached run's word is the library's and the machine window's (ADR-0086).
    @Test func aNetworkOffUntilRestartReadsAlikeEverywhere() {
        #expect(MachineStatus.Overlay.network(.detached).title == "Network Off Until Restart")
    }

    @Test func rulesSayTheirDefaults() throws {
        let name = try EgressRule("example.com")
        let range = try EgressRule("10.0.0.0/8")
        let udp = try EgressRule("udp 10.0.0.0/8:53")
        #expect(MachineSettingsWords.transport(of: name) == "TCP" && MachineSettingsWords.ports(of: name) == "80, 443")
        #expect(
            MachineSettingsWords.transport(of: range) == "TCP and UDP" && MachineSettingsWords.ports(of: range) == "All"
        )
        #expect(MachineSettingsWords.transport(of: udp) == "UDP" && MachineSettingsWords.ports(of: udp) == "53")
        #expect(
            MachineSettingsWords.destination(of: try EgressRule(transport: nil, destination: .preset(.github)))
                == "GitHub")
    }

    @Test func refusalsSayWhy() throws {
        #expect(MachineSettingsWords.destinationRefused(.blank) == nil)
        #expect(MachineSettingsWords.destinationRefused(.rule(try EgressRule("example.com"))) == nil)
        #expect(
            MachineSettingsWords.destinationRefused(.allowed(try EgressRule("example.com")))
                == "“example.com” is allowed already.")
        #expect(
            MachineSettingsWords.destinationRefused(.refused(.empty))
                == "OSMates can’t read this destination: the rule is empty.")
        #expect(
            MachineSettingsWords.destinationRefused(.refused(.wildcardTooWide("*.com")))
                == "OSMates can’t read this destination: *.com: a wildcard needs at least two labels after *.",
            "one period")
        #expect(
            MachineSettingsWords.networkNameTaken(by: .hostOnly)
                == "Other machines use a host-only network of this name.")
    }

    @Test func countsReadAsWords() {
        #expect(
            MachineSettingsWords.keepConsequence(deletes: 1, of: "debian").hasPrefix(
                "OSMates deletes 1 automatic snapshot of"))
        #expect(
            MachineSettingsWords.keepConsequence(deletes: 2, of: "debian").hasPrefix(
                "OSMates deletes 2 automatic snapshots of"))
        #expect(MachineSettingsWords.recordings(nil) == nil && MachineSettingsWords.recordings(0) == "None yet")
        #expect(
            MachineSettingsWords.recordings(1) == "1 recording" && MachineSettingsWords.recordings(3) == "3 recordings")
        #expect(MachineSettingsWords.readOnly(of: "src") == "Read Only for “src”")
    }

    // ADR-0243: the rule count reads as words, not as its markup.
    @Test func theReachCountsAnAllowlistsRules() {
        #expect(
            MachineSettingsWords.network(MachineReach.Network(mode: .allowlist, rules: 1))
                == "Allowed Destinations Only, 1 rule")
        #expect(
            MachineSettingsWords.network(MachineReach.Network(mode: .allowlist, rules: 3))
                == "Allowed Destinations Only, 3 rules")
        #expect(MachineSettingsWords.network(MachineReach.Network(mode: .blocked, rules: 0)) == "Blocked")
    }

    @Test func forwardsSayBothEnds() {
        let forward = PortForward(hostPort: 8080, guestPort: 80)
        #expect(MachineSettingsWords.forwardFrom(forward) == "localhost:8080")
        #expect(MachineSettingsWords.forwardTo(forward) == "To localhost:80 in the machine")
        #expect(
            MachineSettingsWords.forwardState(ForwardStatus(forward: forward, state: .listening, connections: 2))
                == "Listening, 2 connections")
    }

    @Test func noWordHasADashOrAMiddleDot() throws {
        let notes: [MachineSettingsModel.EgressNote] =
            [
                .fullSpeedAfterRestart, .offUntilRestart, .appliesAtStart, .relayed(now: true), .relayed(now: false),
            ] + MacReach.allCases.flatMap { [.reaches($0), .reachesAfterRestart($0), .reachesAtStart($0)] }
        let words =
            notes.map { MachineSettingsWords.egressNote($0, of: "debian") }
            + [NetworkSpec.Mode.shared, .hostOnly].flatMap {
                [MachineSettingsWords.reach(of: $0), MachineSettingsWords.newNetwork($0)]
            } + [MachineSettingsWords.reach(of: nil), MachineSettingsWords.namedNetworkRestarts]
            + EgressPreset.allCases.map(MachineSettingsWords.preset)
        for word in words {
            #expect(!word.contains("\u{2014}") && !word.contains("\u{00B7}"), "\(word)")
        }
    }
}
