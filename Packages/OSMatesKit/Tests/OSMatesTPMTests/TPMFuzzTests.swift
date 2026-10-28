import Foundation
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesTPM

// libtpms as OSMates links it, against the commands a guest's TPM driver sends (ADR-0022, ADR-0103).
enum TPMFuzzTargets {
    static let all: [FuzzTarget] = [TPMFuzz.target]
    static let names = all.map(\.name)

    static func named(_ name: String) -> FuzzTarget {
        guard let target = all.first(where: { $0.name == name }) else { fatalError("no fuzz target named \(name)") }
        return target
    }
}

// Each target in a child of its own, at most OSMATES_FUZZ_JOBS at once beside the other modules' targets; `make test`
// runs it after the unit tests.
@Suite struct TPMFuzzTests {
    @Test(.timeLimit(.minutes(FuzzCampaign.timeLimitMinutes)), arguments: TPMFuzzTargets.names)
    func survives(_ name: String) async throws {
        guard let campaign = try FuzzCampaign.make(for: TPMFuzzTargets.named(name)) else { return }
        let survived = await FuzzCampaign.slots.run {
            await #expect(processExitsWith: .success) { [campaign = campaign as FuzzCampaign] in
                FuzzRunner.run(TPMFuzzTargets.named(campaign.target), campaign)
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
        guard let (name, file) = FuzzCampaign.replay, TPMFuzzTargets.names.contains(name) else { return }
        try FuzzRunner.replay(TPMFuzzTargets.named(name), file: file)
    }

    @Test(.enabled(if: FuzzCampaign.writesSeeds)) func writesSeeds() throws {
        for target in TPMFuzzTargets.all {
            try FuzzCorpus.write(target.seeds, of: target.name)
        }
    }

    @Test func everyTargetHasACorpus() throws {
        for name in TPMFuzzTargets.names {
            #expect(try !FuzzCorpus.inputs(of: name).isEmpty, "\(name)")
        }
    }

    @Test func everyCorpusHasATarget() throws {
        #expect(FuzzCorpus.suites["TPMFuzzTests"] == TPMFuzzTargets.names)
        #expect(try FuzzCorpus.orphans() == [])
    }
}

// Commands of up to libtpms' buffer, from any locality, to the one TPM a process has. libtpms keeps global state, so
// each input starts from the permanent state the campaign's first TPM saved, put back before a restart, as a
// machine's reset starts its TPM from its NV state. Every response fits the FIFO's buffer and gives its own size.
enum TPMFuzz {
    static let commandsPerInput = 16

    // The TPM and the state each input starts from, made in the child the first time the target runs.
    final class Bench: Sendable {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "osmates-tpm-fuzz-\(UUID().uuidString)", directoryHint: .isDirectory)
        let tpm: TPM
        let permanent: Data

        init() {
            do {
                tpm = try TPM(state: directory)
                permanent = try Data(contentsOf: directory.appending(path: "tpm2-00.permall"))
            } catch {
                fatalError("tpm-commands: no TPM to fuzz: \(error)")
            }
        }

        func restart() {
            do {
                try permanent.write(to: directory.appending(path: "tpm2-00.permall"))
                try tpm.restart()
            } catch {
                fatalError("tpm-commands: the TPM did not start again from its first state: \(error)")
            }
        }
    }

    static let bench = Mutex<Bench?>(nil)

    static var started: Bench {
        bench.withLock { bench in
            if let bench { return bench }
            let made = Bench()
            bench = made
            atexit {
                if let directory = TPMFuzz.bench.withLock({ $0?.directory }) {
                    try? FileManager.default.removeItem(at: directory)
                }
            }
            return made
        }
    }

    static let target = FuzzTarget(
        name: "tpm-commands", maximumSize: 8192,
        words: [0x8001, 0x8002, 0x4000_0001, 0x4000_0009, 0x0000_0131, 0x0000_017A, 4096],
        tokens: commands.map(\.bytes), seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let bench = started
        bench.restart()
        for _ in 0..<commandsPerInput where !input.isExhausted {
            let locality = UInt8(input.choice(5))
            let command = Data(input.bytes(upTo: bench.tpm.bufferSize))
            let response = bench.tpm.execute(command, locality: locality)
            guard response.count >= 10, response.count <= bench.tpm.bufferSize else {
                fatalError("tpm-commands: a response of \(response.count) bytes")
            }
            let size = response.prefix(6).suffix(4).reduce(0) { $0 << 8 | Int($1) }
            guard size == response.count else {
                fatalError("tpm-commands: a response of \(response.count) bytes says it has \(size)")
            }
        }
    }

    // MARK: - Seeds, as EDK2's Tcg2Dxe, Linux's tpm_tis and Windows' TBS send them

    static func big<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian, Array.init)
    }

    // A command: its tag, its size and its code, then the rest.
    static func command(_ tag: UInt16, _ code: UInt32, _ rest: [UInt8]) -> [UInt8] {
        big(tag) + big(UInt32(10 + rest.count)) + big(code) + rest
    }

    // A password session with an empty password.
    static let password = big(UInt32(9)) + big(UInt32(0x4000_0009)) + [0, 0, 0, 0, 0]

    static let startup = FuzzSeed("startup", command(0x8001, 0x144, big(UInt16(0))))
    static let commands: [FuzzSeed] = [
        FuzzSeed("self-test", command(0x8001, 0x143, [1])),
        FuzzSeed("get-random", command(0x8001, 0x17B, big(UInt16(32)))),
        FuzzSeed("properties", command(0x8001, 0x17A, big(UInt32(6)) + big(UInt32(0x100)) + big(UInt32(64)))),
        FuzzSeed(
            "pcr-extend",
            command(
                0x8002, 0x182,
                big(UInt32(16)) + password + big(UInt32(1)) + big(UInt16(0x0B)) + [UInt8](repeating: 0x5A, count: 32))),
        FuzzSeed("pcr-read", command(0x8001, 0x17E, big(UInt32(1)) + big(UInt16(0x0B)) + [3, 0, 0, 1])),
        // A P-256 storage key under the owner hierarchy: restricted, decrypt, AES-128 CFB.
        FuzzSeed(
            "create-primary",
            command(
                0x8002, 0x131,
                big(UInt32(0x4000_0001)) + password + big(UInt16(4)) + big(UInt16(0)) + big(UInt16(0)) + big(UInt16(26))
                    + big(UInt16(0x23)) + big(UInt16(0x0B)) + big(UInt32(0x0003_0072)) + big(UInt16(0))
                    + big(UInt16(0x06)) + big(UInt16(128)) + big(UInt16(0x43)) + big(UInt16(0x10)) + big(UInt16(0x03))
                    + big(UInt16(0x10)) + big(UInt16(0)) + big(UInt16(0)) + big(UInt16(0)) + big(UInt32(0)))),
        FuzzSeed("shutdown", command(0x8001, 0x145, big(UInt16(0)))),
    ]

    static func program(_ commands: [FuzzSeed]) -> [UInt8] {
        var program = FuzzProgram()
        for command in commands {
            program.choice(0, of: 5)
            program.bytes(command.bytes)
        }
        return program.bytes
    }

    static var seeds: [FuzzSeed] {
        [FuzzSeed("startup", program([startup]))]
            + commands.map { FuzzSeed($0.label, program([startup, $0])) }
    }
}
