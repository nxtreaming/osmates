import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

// What the use cases read of a guest's own output (ADR-0073, ADR-0103), and of a recording's index (ADR-0101).
enum ApplicationFuzzTargets {
    static let all: [FuzzTarget] = [ConsoleFaultsFuzz.target, RecordingIndexFuzz.target]
    static let names = all.map(\.name)

    static func named(_ name: String) -> FuzzTarget {
        guard let target = all.first(where: { $0.name == name }) else { fatalError("no fuzz target named \(name)") }
        return target
    }
}

// Each target in a child of its own, at most OSMATES_FUZZ_JOBS at once; `make test` runs it after the unit tests.
@Suite struct ApplicationFuzzTests {
    @Test(
        .timeLimit(.minutes(FuzzCampaign.timeLimitMinutes(of: ApplicationFuzzTargets.names))),
        arguments: ApplicationFuzzTargets.names)
    func survives(_ name: String) async throws {
        guard let campaign = try FuzzCampaign.make(for: ApplicationFuzzTargets.named(name)) else { return }
        let survived = await FuzzCampaign.slots.run {
            await #expect(processExitsWith: .success) { [campaign = campaign as FuzzCampaign] in
                FuzzRunner.run(ApplicationFuzzTargets.named(campaign.target), campaign)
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
        guard let (name, file) = FuzzCampaign.replay, ApplicationFuzzTargets.names.contains(name) else { return }
        try FuzzRunner.replay(ApplicationFuzzTargets.named(name), file: file)
    }

    @Test(.enabled(if: FuzzCampaign.writesSeeds)) func writesSeeds() throws {
        for target in ApplicationFuzzTargets.all {
            try FuzzCorpus.write(target.seeds, of: target.name)
        }
    }

    @Test func everyTargetHasACorpus() throws {
        for name in ApplicationFuzzTargets.names {
            #expect(try !FuzzCorpus.inputs(of: name).isEmpty, "\(name)")
        }
    }

    @Test func everyCorpusHasATarget() throws {
        #expect(FuzzCorpus.suites["ApplicationFuzzTests"] == ApplicationFuzzTargets.names)
        #expect(try FuzzCorpus.orphans() == [])
    }
}

// Console lines of up to a KiB, as the console log hands them over, to the faults a machine reports, with the guest
// starting over between some. A fault's message is printable ASCII within its limit, and an input, far shorter than
// the watch's interval, reports each kind at most once.
enum ConsoleFaultsFuzz {
    static let lineLimit = 1024

    static let target = FuzzTarget(
        name: "console-faults", maximumSize: 8192,
        tokens: [
            "Kernel panic - not syncing: ", "---[ end Kernel panic - not syncing: ", "Internal error: ",
            "Unable to handle kernel ", " at virtual address ", "kernel BUG at ", "BUG: Bad page state in process ",
            " error, dev ", ", sector ", "Buffer I/O error on dev ", "EXT4-fs error (device ", "BTRFS error (device ",
            "[    1.000000] ", "[    T1] ", "\u{1B}[31m", "\r\n",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let reported = Mutex<[GuestKernelFault.Kind: Int]>([:])
        let faults = ConsoleFaults { fault in
            guard fault.message.utf8.count <= GuestKernelFault.messageLimit,
                fault.message.unicodeScalars.allSatisfy({ (0x20...0x7E).contains($0.value) })
            else { fatalError("console-faults: a message that is not printable within its limit") }
            reported.withLock { $0[fault.kind, default: 0] += 1 }
        }
        while !input.isExhausted {
            if input.byte() == 0 {
                faults.guestRestarted()
            } else {
                faults.read(String(decoding: input.bytes(upTo: lineLimit), as: UTF8.self))
            }
        }
        guard reported.withLock({ $0.values.allSatisfy { $0 <= 1 } }) else {
            fatalError("console-faults: a kind reported twice within the watch's interval")
        }
    }

    static func program(_ lines: [String?]) -> [UInt8] {
        var program = FuzzProgram()
        for line in lines {
            if let line {
                program.byte(1)
                program.bytes(Array(line.utf8))
            } else {
                program.byte(0)
            }
        }
        return program.bytes
    }

    // The lines GuestKernelFaultTests reads: a panic with its end and a restart, oopses, disk errors, lines a process
    // chose, and a panic behind systemd's status line and escapes.
    static var seeds: [FuzzSeed] {
        [
            FuzzSeed(
                "panic",
                program([
                    "[  132.212345] Kernel panic - not syncing: sysrq triggered crash",
                    "[  132.912345] ---[ end Kernel panic - not syncing: sysrq triggered crash ]---", nil,
                    "[    1.000000][    T1] Kernel panic - not syncing: x",
                ])),
            FuzzSeed(
                "oops",
                program([
                    "[   10.000001] Internal error: Oops: 0000000096000004 [#1] SMP",
                    "[   10.000001] Unable to handle kernel paging request at virtual address dead000000000108",
                    "[   10.000001] kernel BUG at mm/slub.c:430!",
                    "[   10.000001] BUG: Bad page state in process kswapd0  pfn:4a2f1",
                ])),
            FuzzSeed(
                "storage",
                program([
                    "[   20.5] I/O error, dev vda, sector 2048 op 0x1:(WRITE) flags 0x800 phys_seg 1 prio class 0",
                    "[   20.5] Buffer I/O error on dev vda1, logical block 0, lost async page write",
                    "[   20.5] EXT4-fs (vda1): Remounting filesystem read-only",
                    "[   20.5] BTRFS critical (device vda3): corrupt leaf: root=2 block=30588928 slot=10",
                ])),
            FuzzSeed(
                "forged",
                program([
                    "[   30.0] process '/tmp/Kernel panic - not syncing: x' started with executable stack",
                    "[   30.0] audit: comm [   31.0] Kernel panic - not syncing: forged",
                    "Unable to handle kernel[1234]: unhandled exception",
                    "[   40.0] watchdog: BUG: soft lockup - CPU#0 stuck for 26s! [systemd-udevd:250]",
                ])),
            FuzzSeed(
                "escapes",
                program([
                    "\r\u{1B}[K[**    ] (1 of 6) Job dev-ttyAMA0.device/start running (1min 37s / 1min 34s)"
                        + "[  132.212345] Kernel panic - not syncing: sysrq triggered crash\r\n",
                    "[ 1.5] Kernel panic - not syncing: \u{07}bell\u{1B}[31mred\u{1B}[0m é"
                        + String(repeating: "x", count: 400),
                ])),
        ]
    }
}
