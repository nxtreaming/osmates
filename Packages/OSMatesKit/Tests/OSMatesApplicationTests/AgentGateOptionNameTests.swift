import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// An agent names no item of the Mac, and brings none there, whose name starts with -.
extension AgentGateTests {
    static let optionLike = "/Users/me/Downloads/--files-from=list"

    @Test func refusesAgentsPathsOnTheMacNamedLikeOptions() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let gate = world.gate(try await world.session())
        world.files.addFolder(Self.optionLike)
        world.files.alias("/Users/me/Downloads/link", to: Self.optionLike)
        let process = GuestProcessRequest(["true"])
        let requests: [JobRequest] = [
            .transfer(
                FileTransfer(machine: "dev", direction: .push, paths: FileCopy(host: Self.optionLike, guest: "/tmp/a"))),
            .transfer(
                FileTransfer(
                    machine: "dev", direction: .push, paths: FileCopy(host: "/Users/me/Downloads/link", guest: "/tmp/a")
                )),
            .transfer(
                FileTransfer(
                    machine: "dev", direction: .pull, paths: FileCopy(host: "/Users/me/Downloads/-new", guest: "/tmp/a")
                )),
            .run(
                RunRequest(
                    source: "dev", process: process, copiesIn: [FileCopy(host: Self.optionLike, guest: "/tmp/a")])),
            .run(
                RunRequest(
                    source: "dev", process: process,
                    copiesOut: [FileCopy(host: "/Users/me/Downloads/-out", guest: "/tmp/a")])),
            .run(RunRequest(source: "dev", process: process, workspace: WorkspaceRequest(folder: Self.optionLike))),
            .workspacePush(machine: "dev", request: WorkspaceRequest(folder: Self.optionLike), replace: false),
            .workspaceDiff(machine: "dev", output: "/Users/me/Downloads/-app.patch"),
            .clipboard(ClipboardFileTransfer(machine: "dev", direction: .toGuest, paths: [Self.optionLike])),
        ]
        for request in requests {
            await #expect("\(request)") {
                _ = try await gate.startJob(request, media: nil)
            } throws: { error in
                "\(error)".contains("has a name that starts with -, which an agent cannot use on this Mac")
            }
        }
        #expect(try await world.access.approvals(after: nil, waiting: .zero).isEmpty, "no question was asked")
        #expect(try await world.queue.jobs().isEmpty, "no job started")
    }

    // A pull into a folder takes the guest's name.
    @Test func refusesAgentsPullsOfGuestItemsNamedLikeOptions() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let gate = world.gate(try await world.session())
        let process = GuestProcessRequest(["true"])
        let requests: [JobRequest] = [
            .transfer(
                FileTransfer(
                    machine: "dev", direction: .pull,
                    paths: FileCopy(host: "/Users/me/Downloads", guest: "/tmp/--files-from=list"))),
            .transfer(
                FileTransfer(
                    machine: "dev", direction: .pull,
                    paths: FileCopy(host: "/Users/me/Downloads", guest: #"C:\Users\me\-x"#))),
            .run(
                RunRequest(
                    source: "dev", process: process,
                    copiesOut: [FileCopy(host: "/Users/me/Downloads", guest: "/tmp/-out/")])),
        ]
        for request in requests {
            await #expect("\(request)") {
                _ = try await gate.startJob(request, media: nil)
            } throws: { error in
                "\(error)".contains("has a name that starts with -, which an agent cannot copy to this Mac")
            }
        }
        #expect(try await world.access.approvals(after: nil, waiting: .zero).isEmpty, "no question was asked")
        #expect(try await world.queue.jobs().isEmpty, "no job started")
    }

    // A - inside a name, or a push to a guest name that starts with one, is only asked about.
    @Test func asksAboutNamesWithADashElsewhere() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let gate = world.gate(try await world.session())
        for paths in [
            FileCopy(host: "/Users/me/Downloads/a-b.txt", guest: "/tmp/a"),
            FileCopy(host: "/Users/me/Downloads/a.txt", guest: "/tmp/-a"),
        ] {
            await #expect("\(paths)") {
                _ = try await gate.startJob(
                    .transfer(FileTransfer(machine: "dev", direction: .push, paths: paths)), media: nil)
            } throws: { error in
                guard case .approvalPending = error as? ServiceError else { return false }
                return true
            }
        }
    }
}
