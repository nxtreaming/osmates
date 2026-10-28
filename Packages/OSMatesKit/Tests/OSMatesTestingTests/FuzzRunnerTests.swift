import Foundation
import OSMatesTesting
import Synchronization
import Testing

// Targets whose failures the harness must report, each in a child of its own.
enum RunnerTargets {
    static let all = [traps, sleeps, ordered, ends]

    static func named(_ name: String) -> FuzzTarget {
        guard let target = all.first(where: { $0.name == name }) else { fatalError("no runner target \(name)") }
        return target
    }

    static let traps = FuzzTarget(name: "runner-traps", maximumSize: 64, seeds: []) { bytes in
        if bytes.starts(with: "boom".utf8) { fatalError("runner-traps: the input said boom") }
    }

    static let sleeps = FuzzTarget(name: "runner-sleeps", maximumSize: 64, inputLimit: .seconds(1), seeds: []) {
        bytes in
        if bytes.starts(with: "slow".utf8) { Thread.sleep(forTimeInterval: 3) }
    }

    // Fails unless the inputs come a, b, c.
    static let seen = Mutex<[UInt8]>([])
    static let ordered = FuzzTarget(name: "runner-ordered", maximumSize: 64, seeds: []) { bytes in
        let order = seen.withLock { seen in
            seen += bytes.prefix(1)
            return seen
        }
        if order.count == 3, order != Array("abc".utf8) { fatalError("runner-ordered: \(order)") }
    }

    static let ends = FuzzTarget(name: "runner-ends", maximumSize: 64, testMutations: 50, seeds: []) { _ in }
}

@Suite(.timeLimit(.minutes(1))) struct FuzzRunnerTests {
    // A corpus folder of the named files.
    static func corpus(_ files: [String: String]) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "osmates-fuzz-corpus-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, contents) in files {
            try Data(contents.utf8).write(to: folder.appending(path: name))
        }
        return folder
    }

    static func campaign(_ target: FuzzTarget, _ files: [String: String], mutations: Int = 0) throws -> FuzzCampaign {
        let folder = try corpus(files)
        var campaign = try #require(try FuzzCampaign.make(for: target, environment: [:], corpus: folder))
        campaign.mutations = mutations
        return campaign
    }

    static func remove(_ campaign: FuzzCampaign) {
        FuzzRunner.removeWork(of: campaign)
        try? FileManager.default.removeItem(atPath: campaign.corpus)
    }

    @Test func aTrapFailsTheChildAndLeavesItsInput() async throws {
        let campaign = try Self.campaign(RunnerTargets.traps, ["a-fine": "fine", "b-boom": "boom!"])
        defer { Self.remove(campaign) }
        await #expect(processExitsWith: .failure) { [campaign = campaign as FuzzCampaign] in
            FuzzRunner.run(RunnerTargets.named(campaign.target), campaign)
        }
        let finding = try FuzzRunner.finding(of: campaign)
        #expect(finding.input == Array("boom!".utf8))
        #expect(finding.kind == .crashed)
        #expect(finding.name == "crash-69fee3d9f850")
        #expect(String(decoding: finding.standardError, as: UTF8.self).contains("runner-traps: the input said boom"))
        #expect(finding.issue.contains("OSMATES_FUZZ_REPLAY=runner-traps:"))
        #expect(finding.issue.contains("Input (base64): Ym9vbSE="))
    }

    @Test func anInputPastItsLimitIsSlow() async throws {
        let campaign = try Self.campaign(RunnerTargets.sleeps, ["slow": "slow"])
        defer { Self.remove(campaign) }
        await #expect(processExitsWith: .failure) { [campaign = campaign as FuzzCampaign] in
            FuzzRunner.run(RunnerTargets.named(campaign.target), campaign)
        }
        let finding = try FuzzRunner.finding(of: campaign)
        #expect(finding.kind == .slow)
        #expect(finding.input == Array("slow".utf8))
    }

    @Test func aReplayPastItsLimitAborts() async throws {
        let folder = try Self.corpus(["slow": "slow"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "slow")
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            [file = file as URL] in
            try? FuzzRunner.replay(RunnerTargets.sleeps, file: file)
        }
        let errors = result.map { String(decoding: $0.standardErrorContent, as: UTF8.self) } ?? ""
        #expect(errors.contains("osmates-fuzz: runner-sleeps ran one input for over 1 s"))
    }

    @Test func replaysTheCorpusInTheOrderOfItsNames() async throws {
        let campaign = try Self.campaign(RunnerTargets.ordered, ["2-b": "b", "3-c": "c", "1-a": "a"])
        defer { Self.remove(campaign) }
        await #expect(processExitsWith: .success) { [campaign = campaign as FuzzCampaign] in
            FuzzRunner.run(RunnerTargets.named(campaign.target), campaign)
        }
    }

    @Test func aTargetThatEndsItsBudgetExitsWithSuccess() async throws {
        let campaign = try Self.campaign(RunnerTargets.ends, ["one": "x"], mutations: 50)
        defer { Self.remove(campaign) }
        await #expect(processExitsWith: .success) { [campaign = campaign as FuzzCampaign] in
            FuzzRunner.run(RunnerTargets.named(campaign.target), campaign)
        }
        #expect(FuzzRunner.summary(of: campaign).contains { $0.contains("1 corpus inputs and 50 mutations") })
    }

    @Test func runsOnlyTheTargetsItIsAskedFor() throws {
        #expect(
            try FuzzCampaign.make(for: RunnerTargets.ends, environment: ["OSMATES_FUZZ_TARGETS": "xhci,nvme-prp"])
                == nil)
        let campaign = try #require(
            try FuzzCampaign.make(for: RunnerTargets.ends, environment: ["OSMATES_FUZZ_TARGETS": "xhci, runner-ends"]))
        defer { FuzzRunner.removeWork(of: campaign) }
        #expect(campaign.mutations == 50 && campaign.seconds == nil, "make test's fixed count")
        #expect(campaign.seed == FuzzCampaign.fnv1a("runner-ends"))
        #expect(campaign.inputSeconds == FuzzCampaign.testInputSeconds)
        let fuzzing = try #require(
            try FuzzCampaign.make(
                for: RunnerTargets.ends,
                environment: ["OSMATES_FUZZ_SECONDS": "60", "OSMATES_FUZZ_SEED": "7", "OSMATES_FUZZ_OUTPUT": "/tmp/f"]))
        defer { FuzzRunner.removeWork(of: fuzzing) }
        #expect(fuzzing.mutations == nil && fuzzing.seconds == 60 && fuzzing.seed == 7)
        #expect(fuzzing.findings == "/tmp/f/findings/runner-ends")
        #expect(fuzzing.inputSeconds == FuzzCampaign.fuzzInputSeconds)
    }

    @Test func runsNoMoreChildrenAtOnceThanItsSlots() async throws {
        let slots = FuzzSlots(permits: 2)
        let running = Mutex((now: 0, most: 0))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<3 {
                group.addTask {
                    try await slots.run {
                        running.withLock {
                            $0.now += 1
                            $0.most = max($0.most, $0.now)
                        }
                        try await Task.sleep(for: .milliseconds(100))
                        running.withLock { $0.now -= 1 }
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(running.withLock { $0.most } == 2)
    }
}
