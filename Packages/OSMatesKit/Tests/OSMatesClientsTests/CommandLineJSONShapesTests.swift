import Foundation
import OSMatesClients
import OSMatesDomain
import Testing

// `--json` writes a machine's failure as the error object, OSMates' words as one escaped string and the machine as
// its details, and `PublishedJSON.decoder()` reads it back (ADR-0169).
@Suite struct CommandLineJSONShapesTests {
    static let failure = Explanation(
        code: "machineNotRunning", problem: "The guest said \(guest: "no\u{1B}[2J"); start it.",
        actions: [.start(machine: "dev", withoutNetwork: false, queue: false)], kind: .temporary)

    static let info: MachineInfo = {
        let machine = MachineConfiguration(
            name: "dev", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()), account: GuestAccount(user: "ana"),
            lastBuild: AppBuild(version: "0.1.0", signature: "cdhash:1"))
        return MachineInfo(
            status: VirtualMachineStatus(
                id: machine.id, name: "dev", state: .failed, pauseReason: .hostAsleep, failure: failure),
            configuration: machine, agent: GuestAgentStatus(problem: "The agent said \(guest: "<x>")"))
    }()

    static func object(_ value: some Encodable) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: CommandLineJSON.document(value)) as? [String: Any])
    }

    @Test func aFailureIsTheErrorObject() throws {
        let status = try #require(try Self.object(Self.info)["status"] as? [String: Any])
        let failure = try #require(status["failure"] as? [String: Any])
        #expect(failure["code"] as? String == "machineNotRunning" && failure["kind"] as? String == "temporary")
        #expect(failure["message"] as? String == Self.failure.text.description)
        let action = try #require((failure["actions"] as? [[String: Any]])?.first)
        #expect(action["command"] as? String == "osmates vm start dev" && action["destructive"] as? Bool == false)
        #expect(failure["problem"] == nil && status["pauseReason"] as? String == "hostAsleep")
    }

    @Test func textIsOneEscapedString() throws {
        let agent = try #require(try Self.object(Self.info)["agent"] as? [String: Any])
        #expect(agent["problem"] as? String == Self.info.agent?.problem?.description)
    }

    @Test func aMachineHoldsNoRecordOfOSMatesOwn() throws {
        let configuration = try #require(try Self.object(Self.info)["configuration"] as? [String: Any])
        #expect(configuration["version"] == nil && configuration["generation"] == nil)
        #expect(configuration["cpuCount"] as? Int == 2 && configuration["lastBuild"] != nil)
    }

    @Test func theDecoderReadsItBack() throws {
        let read = try PublishedJSON.decoder().decode(MachineInfo.self, from: CommandLineJSON.document(Self.info))
        #expect(read.status.failure?.code == "machineNotRunning" && read.status.failure?.kind == .temporary)
        #expect(read.status.failure?.text.description == Self.failure.text.description)
        #expect(read.agent?.problem?.description == Self.info.agent?.problem?.description)
        #expect(read.configuration == Self.info.configuration && read.status.pauseReason == .hostAsleep)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(MachineInfo.self, from: CommandLineJSON.document(Self.info))
        }
    }
}
