import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

extension JobQueueTests {
    @Test func aThrowawayRunHasTheClipboardOff() async throws {
        var source = try await source(.windows)
        source.clipboard = .both
        try await store.update(source)

        let job = try await jobs.startJob(.run(RunRequest(source: "base", process: GuestProcessRequest(["echo"]))))
        var clone: MachineConfiguration?
        for _ in 0..<500 where clone == nil {
            if let id = launcher.launched.first(where: { $0 != source.id }) {
                clone = await store.configurations[id]
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(clone?.clipboard == .off)
        try await jobs.cancelJob(job.id)
    }

    // A throwaway run gives an agent no folder of the Mac; that waits for SF-02's approval (ADR-0043).
    @Test func aThrowawayRunHasNoShares() async throws {
        var source = try await source(.windows)
        source.shares = [SharedFolder(name: "work", folder: URL(filePath: "/Users/dat/work"))]
        try await store.update(source)

        let job = try await jobs.startJob(.run(RunRequest(source: "base", process: GuestProcessRequest(["echo"]))))
        var clone: MachineConfiguration?
        for _ in 0..<500 where clone == nil {
            if let id = launcher.launched.first(where: { $0 != source.id }) {
                clone = await store.configurations[id]
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        let launched = try #require(clone)
        #expect(launched.shares.isEmpty)
        #expect(await store.configurations[source.id]?.shares.count == 1, "the source keeps its own")
        try await jobs.cancelJob(job.id)
    }

    @Test func runsAClipboardFileJob() async throws {
        _ = try await runningMachine()
        host[file: "/Users/dat/a.txt"] = Data("a".utf8)

        let pushed = try await finished(
            try await jobs.startJob(
                .clipboard(ClipboardFileTransfer(machine: "dev", direction: .toGuest, paths: ["/Users/dat/a.txt"]))))
        guard case .clipboard(let copy) = pushed.result else { throw TestFailure() }
        #expect(copy.paths.count == 1 && copy.paths[0].hasSuffix("\\a.txt"))
        #expect(
            control.guest.clipboardSets.map(\.content) == [ClipboardContent(), ClipboardContent(files: copy.paths)],
            "the guest's clipboard is empty while the files copy")
        #expect(control.guest.clipboardSets.map(\.origin) == [.host, .host])
        #expect(pushed.summary == "Put /Users/dat/a.txt on dev's clipboard")
        #expect(pushed.progress == JobProgress(fraction: 1, message: "Copying the files"))

        control.guest.copyInGuest(ClipboardContent(files: ["C:\\Users\\dat\\b.txt"]), fileBytes: 3)
        let pulled = try await finished(
            try await jobs.startJob(
                .clipboard(ClipboardFileTransfer(machine: "dev", direction: .toMac, paths: ["/Users/dat/out"]))))
        guard case .clipboard(let back) = pulled.result else { throw TestFailure() }
        #expect(back.paths == ["/Users/dat/out/b.txt"])
        #expect(host.extracted(into: "/Users/dat/out") == Data("tar of the guest folder".utf8))
        #expect(host.fromGuest.map(\.path) == ["/Users/dat/out"], "only the copy to the Mac")
        #expect(host.fromGuest.map(\.unpacking) == [.items(["b.txt"])])

        _ = try await control.guest.setClipboard(
            ClipboardContent(files: ["C:\\Users\\dat\\c.txt"]), origin: .mac, concealed: false)
        let withheld = try await finished(
            try await jobs.startJob(
                .clipboard(ClipboardFileTransfer(machine: "dev", direction: .toMac, paths: ["/Users/dat/out2"]))))
        #expect(withheld.state == .failed)
        #expect(withheld.failure?.description.contains("pasted from the Mac") == true)
    }

    @Test func cancellingAClipboardFileJobKillsTheGuestsTar() async throws {
        _ = try await runningMachine()
        control.guest.copyInGuest(ClipboardContent(files: ["C:\\Users\\dat\\b.txt"]), fileBytes: 3)
        control.guest.endless = ["osmates-agent"]
        let job = try await jobs.startJob(
            .clipboard(ClipboardFileTransfer(machine: "dev", direction: .toMac, paths: ["/Users/dat/out"])))
        // A cancel before the tar's start starts nothing.
        try await eventually { control.guest.startedProcesses.count == 1 }
        #expect(try await jobs.job(job.id, waiting: .zero).state == .running)
        #expect(try await jobs.jobs().first?.summary == "Copy the files on dev's clipboard to /Users/dat/out")

        try await jobs.cancelJob(job.id)

        #expect(try await finished(job).state == .cancelled)
        // The release follows the agent's answer in a task of its own (ADR-0071).
        try await eventually { !control.guest.releasedProcesses.isEmpty }
        let tar = try #require(control.guest.releasedProcesses.first)
        #expect(control.guest.releasedProcesses == [tar], "releasing a process kills what still runs of it")
        #expect(host.extracted(into: "/Users/dat/out") == nil, "nothing is kept")
    }
}
