import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// OSMates' own folders, the audit trail's among them, are out of reach of shares, workspaces and every agent's path on
// the Mac (ADR-0098 point 12).
extension AgentGateTests {
    static let supportFolder = URL(filePath: "/Users/dat/Library/Application Support/OSMates")
    static let cachesFolder = URL(filePath: "/Users/dat/Library/Caches/OSMates")

    @Test func refusesAgentsPathsInOSMatesFolders() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let session = try await world.session()
        let gate = AgentGate(
            session: session, supervisor: world.supervisor, queue: world.queue, access: world.access,
            files: world.files, protectedFolders: [Self.supportFolder, Self.cachesFolder])
        let audit = Self.supportFolder.path(percentEncoded: false) + "/Audit"
        let requests: [JobRequest] = [
            .transfer(
                FileTransfer(
                    machine: "dev", direction: .pull, paths: FileCopy(host: audit + "/x.jsonl", guest: "/etc/hostname"))
            ),
            .transfer(
                FileTransfer(
                    machine: "dev", direction: .pull,
                    paths: FileCopy(
                        host: Self.supportFolder.path(percentEncoded: false) + "/Permissions.json", guest: "/etc/passwd"
                    ))),
            .run(
                RunRequest(
                    source: "dev", process: GuestProcessRequest(["true"]),
                    copiesOut: [
                        FileCopy(host: Self.cachesFolder.path(percentEncoded: false) + "/Jobs", guest: "/tmp/x")
                    ])),
            .workspaceDiff(machine: "dev", output: audit + "/diff.patch"),
            .clipboard(
                ClipboardFileTransfer(
                    machine: "dev", direction: .toMac,
                    paths: [Self.supportFolder.path(percentEncoded: false) + "/Workspaces"])),
            .transfer(
                FileTransfer(machine: "dev", direction: .push, paths: FileCopy(host: "/Users/dat", guest: "/tmp/home"))),
        ]
        for request in requests {
            await #expect("\(request.kind)") {
                _ = try await gate.startJob(request, media: nil)
            } throws: { error in
                "\(error)".contains("OSMates' own folders; an agent cannot copy to or from there.")
            }
        }
        #expect(try await world.access.approvals(after: nil, waiting: .zero).isEmpty, "no question was asked")
        #expect(try await world.queue.jobs().isEmpty, "no job started")
    }

    // /System/Volumes/Data/Users is /Users: a path through the firmlink reaches the same folders.
    @Test func refusesAgentsPathsInOSMatesFoldersThroughTheDataVolume() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let session = try await world.session()
        world.files.firmlink("/Users", to: "/System/Volumes/Data/Users")
        let gate = AgentGate(
            session: session, supervisor: world.supervisor, queue: world.queue, access: world.access,
            files: world.files, protectedFolders: [Self.supportFolder, Self.cachesFolder])
        let data = "/System/Volumes/Data" + Self.supportFolder.path(percentEncoded: false)
        for host in [data + "/Audit/000000000001-2026-10-28T07-03-12Z.jsonl", data + "/Permissions.json"] {
            await #expect("\(host)") {
                _ = try await gate.startJob(
                    .transfer(
                        FileTransfer(
                            machine: "dev", direction: .pull, paths: FileCopy(host: host, guest: "/etc/hostname"))
                    ), media: nil)
            } throws: { error in
                "\(error)".contains("is in or holds OSMates' own folders")
            }
        }
        #expect(try await world.access.approvals(after: nil, waiting: .zero).isEmpty, "no question was asked")
        #expect(try await world.queue.jobs().isEmpty, "no job started")
    }
}

extension AgentAccessTests {
    static let commandLine = FakeCodeIdentity.team(
        "/Applications/OSMates.app/Contents/Helpers/osmates", identifier: "com.osmates.OSMates.CLI",
        team: "OSMATES123", organization: "OSMates")

    // A command run from Claude Code's shell names Claude Code, and nothing is saved for it (ADR-0098 point 3).
    @Test func identifiesACommandLineClientWithoutSavingIt() async throws {
        world.processes.run(300, startedAt: Date(timeIntervalSince1970: 300), parent: 1)
        world.processes.run(400, startedAt: Date(timeIntervalSince1970: 400), parent: 300)
        world.processes.run(600, startedAt: Date(timeIntervalSince1970: 600), parent: 400)
        world.identities.sign(try #require(world.processes.owner(300)), as: AgentWorld.claude)
        world.identities.sign(
            try #require(world.processes.owner(400)), as: FakeCodeIdentity.platform("/bin/zsh"))
        world.identities.sign(try #require(world.processes.owner(600)), as: Self.commandLine)

        let found = try #require(world.access.commandLineClient(600, signedAs: "com.osmates.OSMates.CLI"))
        #expect(found.process.processIdentifier == 600)
        #expect(found.client.name == "claude-code" && found.client.organization == "Anthropic PBC")
        #expect(world.permissions.saves == 0)
        #expect(try await world.access.permissions().clients.isEmpty)

        #expect(world.access.commandLineClient(300, signedAs: "com.osmates.OSMates.CLI") == nil, "not the CLI")
        #expect(world.access.commandLineClient(9999, signedAs: "com.osmates.OSMates.CLI") == nil, "not running")
    }
}

extension MachineLibraryTests {
    @Test func refusesAShareOfOSMatesOwnFolders() throws {
        let support = URL(filePath: "/Users/dat/Library/Application Support/OSMates")
        let caches = URL(filePath: "/Users/dat/Library/Caches/OSMates")
        let library = MachineLibrary.fake(store: store, protecting: [support, caches])
        #expect(library.protectedFolders.suffix(2) == [support, caches])
        for folder in [
            support.appending(path: "Workspaces"), support.appending(path: "Audit"), caches,
            URL(filePath: "/Users/dat/Library"),
        ] {
            #expect(throws: ServiceError.self, "\(folder.path)") {
                try library.checkShares([SharedFolder(name: "x", folder: folder, readOnly: true)])
            }
        }
        try library.checkShares([
            SharedFolder(name: "x", folder: URL(filePath: "/Users/dat/Library/Application Support/Other"))
        ])
    }
}
