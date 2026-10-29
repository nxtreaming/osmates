import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0109: the person's clones and throwaway runs keep a machine's keep-awake, so a CI runner's base can carry it;
// machines agents make or clone never get it.
extension MachineLibraryTests {
    @Test func clonesAndRunsKeepKeepsMacAwakeButNotAgents() async throws {
        var source = try await create(request("runner"))
        #expect(source.keepsMacAwake == nil, "off on a new machine")
        source.keepsMacAwake = true
        try await store.update(source)

        let persons = try await library.clone(
            source, files: nil, snapshot: nil, as: "runner-copy", isEphemeral: false, owner: nil)
        #expect(persons.keepsMacAwake == true)
        let run = try await library.clone(
            source, files: nil, snapshot: nil, as: "runner-run", isEphemeral: true, owner: nil)
        #expect(run.keepsMacAwake == true)
        let agents = try await library.clone(
            source, files: nil, snapshot: nil, as: "runner-agent", isEphemeral: false, owner: nil, creator: "claude")
        #expect(agents.keepsMacAwake == nil)
        let agentsRun = try await library.clone(
            source, files: nil, snapshot: nil, as: "runner-agent-run", isEphemeral: true, owner: nil,
            creator: "claude")
        #expect(agentsRun.keepsMacAwake == nil)
    }
}
