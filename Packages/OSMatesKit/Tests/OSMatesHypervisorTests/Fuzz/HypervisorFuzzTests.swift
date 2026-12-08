import Foundation
import OSMatesTesting
import Testing

// The engine's device models against what a guest writes (ADR-0103).
enum HypervisorFuzzTargets {
    static let all: [FuzzTarget] = [
        VirtqueueFuzz.target, XHCIFuzz.target, USBDeviceFuzz.hid, USBDeviceFuzz.serial, USBDeviceFuzz.storage,
        USBAudioFuzz.target, USBVideoFuzz.target, USBPassthroughFuzz.target, NVMeFuzz.prp, NVMeFuzz.commands,
        TPMFuzz.commandResponseBuffer, TPMFuzz.fifo, VirtioFuzz.pci, VirtioFuzz.network, VirtioFuzz.graphics,
        VirtioSocketFuzz.target,
        PlatformDeviceFuzz.mmio, PlatformDeviceFuzz.firmwareConfiguration, AcceleratedGPUFuzz.target,
        USBDeviceFuzz.securityKey, VirtioConsoleFuzz.target, VirtioEntropyFuzz.target,
    ]
    static let names = all.map(\.name)

    static func named(_ name: String) -> FuzzTarget {
        guard let target = all.first(where: { $0.name == name }) else { fatalError("no fuzz target named \(name)") }
        return target
    }
}

// Each target in a child of its own, at most OSMATES_FUZZ_JOBS at once; `make test` runs it after the unit tests.
@Suite struct HypervisorFuzzTests {
    @Test(
        .timeLimit(.minutes(FuzzCampaign.timeLimitMinutes(of: HypervisorFuzzTargets.names))),
        arguments: HypervisorFuzzTargets.names)
    func survives(_ name: String) async throws {
        guard let campaign = try FuzzCampaign.make(for: HypervisorFuzzTargets.named(name)) else { return }
        let survived = await FuzzCampaign.slots.run {
            await #expect(processExitsWith: .success) { [campaign = campaign as FuzzCampaign] in
                FuzzRunner.run(HypervisorFuzzTargets.named(campaign.target), campaign)
            } != nil
        }
        guard survived else {
            let finding = try FuzzRunner.finding(of: campaign)
            Attachment.record(finding.input, named: "\(name)-\(finding.kind.rawValue).bin")
            Attachment.record(finding.standardError, named: "\(name)-stderr.txt")
            Issue.record(Comment(rawValue: finding.issue))
            return
        }
        if campaign.seconds != nil {
            for line in FuzzRunner.summary(of: campaign) { print(line) }
        }
        FuzzRunner.removeWork(of: campaign)
    }

    @Test(.enabled(if: FuzzCampaign.replay != nil)) func replays() throws {
        guard let (name, file) = FuzzCampaign.replay, HypervisorFuzzTargets.names.contains(name) else { return }
        try FuzzRunner.replay(HypervisorFuzzTargets.named(name), file: file)
    }

    @Test(.enabled(if: FuzzCampaign.writesSeeds)) func writesSeeds() throws {
        for target in HypervisorFuzzTargets.all {
            try FuzzCorpus.write(target.seeds, of: target.name)
        }
    }

    @Test func everyTargetHasACorpus() throws {
        for name in HypervisorFuzzTargets.names {
            #expect(try !FuzzCorpus.inputs(of: name).isEmpty, "\(name)")
        }
    }

    // A corpus whose target left the registry would run nowhere, though its row and folder stay. FuzzCorpus.suites
    // names every module's targets, and this registry is its entry.
    @Test func everyCorpusHasATarget() throws {
        #expect(FuzzCorpus.suites["HypervisorFuzzTests"] == HypervisorFuzzTargets.names)
        #expect(try FuzzCorpus.orphans() == [])
    }
}
