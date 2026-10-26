import Foundation
import Testing

@testable import OSMatesDomain

// A workspace's push and diff are host transfers, a run's workspace too (ADR-0077, ADR-0082 point 13);
// AgentGateTests has the questions they raise and the folders that cover them.
@Suite struct AgentOperationWorkspaceTests {
    let dev = MachineFacts(id: VirtualMachineID(), name: "dev", account: "dat")
    let diffs = "/Users/dat/Library/Application Support/OSMates/Workspaces"

    func classify(_ job: JobRequest) throws -> [AgentOperation] {
        try AgentOperation.classify(job, by: "me", media: nil, diffs: diffs) { _ in dev }
    }

    func question(_ operation: AgentOperation?) -> CopyQuestion? {
        if case .copy(let question)? = operation?.question { question } else { nil }
    }

    @Test func aRunsWorkspaceCopiesItsFolderInAndItsDiffOut() throws {
        let run = try classify(
            .run(
                RunRequest(
                    source: "dev", process: GuestProcessRequest(["make"]),
                    workspace: WorkspaceRequest(folder: "/Users/dat/app"), diffOutput: "/Users/dat/out/app.patch")))
        #expect(run.map(\.kind) == [.run, .run, .copy, .copy])
        let (push, diff) = (question(run[2]), question(run[3]))
        #expect(push?.direction == .toGuest && push?.hostPath == "/Users/dat/app" && push?.guestPath == "the workspace")
        #expect(diff?.direction == .toMac && diff?.hostPath == "/Users/dat/out/app.patch")
        #expect(
            run.dropFirst(2).allSatisfy { !$0.needsControl && $0.scopes == [.hostTransfer] }, "copies into the clone")

        let defaulted = try classify(
            .run(
                RunRequest(
                    source: "dev", process: GuestProcessRequest(["make"]),
                    workspace: WorkspaceRequest(folder: "/Users/dat/app", guestPath: "/srv/app"))))
        #expect(question(defaulted[2])?.guestPath == "/srv/app")
        #expect(question(defaulted[3])?.hostPath == diffs)
    }

    @Test func pushAndDiffJobsAreCopies() throws {
        let push = try classify(
            .workspacePush(machine: "dev", request: WorkspaceRequest(folder: "/Users/dat/app"), replace: false))
        #expect(push.count == 1 && push[0].kind == .copy && push[0].needsControl, "into the machine, under its lease")
        #expect(question(push.first)?.hostPath == "/Users/dat/app")
        let diff = try classify(.workspaceDiff(machine: "dev", output: nil))
        #expect(diff.count == 1 && diff[0].kind == .copy && !diff[0].needsControl)
        #expect(question(diff.first)?.direction == .toMac && question(diff.first)?.hostPath == diffs)
        #expect(
            question(try classify(.workspaceDiff(machine: "dev", output: "/tmp/x.patch")).first)?.hostPath
                == "/tmp/x.patch")
    }

    @Test func aPresetsCloneIsAClone() throws {
        let clone = try classify(.cloneMachine(CloneRequest(source: "dev", name: "sbx", preset: .agentSandbox)))
        #expect(clone.map(\.kind) == [.clone, .clone])
        #expect(clone.allSatisfy { $0.question == nil })
    }
}
