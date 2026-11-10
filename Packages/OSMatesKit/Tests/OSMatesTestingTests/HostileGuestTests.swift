import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// The hostile guest says its words wherever a guest can, so a string field added to a guest type fails here until the
// fixture fills it (ADR-0102).
@Suite(.timeLimit(.minutes(1))) struct HostileGuestTests {
    private static func unfilled(_ value: Any, label: String = "") -> [String] {
        if let text = value as? String {
            guard !HostileGuest.hostMade.contains(label), !text.isEmpty else { return [] }
            return text.localizedCaseInsensitiveContains(HostileGuest.canary) ? [] : ["\(label): \(text.prefix(40))"]
        }
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional {
            return mirror.children.first.map { unfilled($0.value, label: label) } ?? []
        }
        return mirror.children.flatMap { child in
            unfilled(child.value, label: child.label.map { $0 == "some" ? label : $0 } ?? label)
        }
    }

    @Test func everyGuestStringIsHostile() async throws {
        let agent = HostileGuest.agent()
        var problems = Self.unfilled(try #require(agent.identity))
        problems += Self.unfilled(try await agent.info())
        problems += Self.unfilled(try await agent.sessionState())
        problems += Self.unfilled(agent.accessibilityTree)
        let clipboard = try await agent.watchClipboard(after: nil, waiting: .zero)
        problems += Self.unfilled(try await agent.readClipboard(.text, of: clipboard))
        problems += Self.unfilled(try await agent.readClipboard(.files, of: clipboard))
        let file = try await agent.read("/root/hostile.txt", offset: 0, length: 1 << 20)
        #expect(String(decoding: file.data, as: UTF8.self).contains("OSMCANARY"))
        #expect(problems.isEmpty, "\(problems)")
        await #expect { try await agent.growDisk(to: 1 << 30) } throws: { error in
            "\(error)".contains("OSMCANARY")
        }
    }

    @Test func fillsEveryGuestField() throws {
        let state = HostileGuest.workerState()
        let machine = HostileGuest.configuration()
        let info = MachineInfo(
            status: VirtualMachineStatus(id: machine.id, name: "vm", state: .running), configuration: machine,
            agent: state.agentStatus, snapshots: [HostileGuest.snapshot(of: machine)], clipboard: state.clipboardStatus,
            shares: state.shares, forwards: state.forwards, rosetta: HostileGuest.rosetta, egress: HostileGuest.egress)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let json = try JSONSerialization.jsonObject(with: encoder.encode(info))
        // Fields of other states than one info holds at once.
        let elsewhere: Set<GuestPath> = [
            "clipboard.channel.locked.user", "clipboard.channel.unavailable.reason", "clipboard.channel.failed.reason",
        ]
        for path in GuestFields.machineInfo where !elsewhere.contains(path) {
            let values = Self.strings(at: path, in: json)
            #expect(
                !values.isEmpty && values.allSatisfy { $0.localizedCaseInsensitiveContains(HostileGuest.canary) },
                "\(path)")
        }
        #expect(state.agentStatus.problem?.quotesGuest == true && state.log.contains("OSMCANARY"))
    }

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
}
