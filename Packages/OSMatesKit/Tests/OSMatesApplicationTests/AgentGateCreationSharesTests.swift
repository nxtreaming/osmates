import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A new machine's shares are the person's to give, as a machine's later shares are (ADR-0201).
extension AgentGateTests {
    @Test func refusesAnAgentsNewMachineWithShares() async throws {
        try await world.grant([.lifecycle], on: .newMachines, for: .always)
        let gate = world.gate(try await world.session())
        let template = try #require(MachineTemplate.named("debian-13"))
        var request = MachineRequest(template: template, name: "shared")
        request.shares = [SharedFolder(name: "Home", folder: FileManager.default.homeDirectoryForCurrentUser)]

        do {
            _ = try await gate.startJob(.createMachine(request), media: nil)
            Issue.record("The agent gave a new machine a share.")
        } catch ServiceError.notPermitted(let denial) {
            #expect(denial.reason == .personOnly)
            #expect(denial.operation == "Sharing a folder of this Mac with a new machine")
        }
        #expect(try await world.supervisor.library().creations.isEmpty)
    }

    // The library's check of a person's request: none of OSMates' own folders.
    @Test func refusesASharedFolderOfOSMatesOwn() async throws {
        let template = try #require(MachineTemplate.named("debian-13"))
        let library = try #require(world.library.protectedFolders.first)
        var request = MachineRequest(template: template, name: "shared")
        request.shares = [SharedFolder(name: "Library", folder: library)]
        #expect(throws: ServiceError.self) {
            try world.library.validate(request)
        }
        request.shares = [SharedFolder(name: "Elsewhere", folder: URL(filePath: "/Users/someone/Projects"))]
        #expect(throws: Never.self) {
            try world.library.validate(request)
        }
    }
}
