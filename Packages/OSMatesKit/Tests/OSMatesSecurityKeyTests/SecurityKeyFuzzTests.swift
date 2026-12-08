import Foundation
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesSecurityKey

// What a guest writes to its security key: CTAPHID reports, and the CTAP commands' CBOR they carry (ADR-0103,
// ADR-0199).
enum SecurityKeyFuzzTargets {
    static let all: [FuzzTarget] = [SecurityKeyFuzz.ctaphid, SecurityKeyFuzz.cbor, SecurityKeyFuzz.commands]
    static let names = all.map(\.name)

    static func named(_ name: String) -> FuzzTarget {
        guard let target = all.first(where: { $0.name == name }) else { fatalError("no fuzz target named \(name)") }
        return target
    }
}

enum SecurityKeyFuzz {
    // Reports of 64 bytes on the broadcast channel and the first two the key gives, which the input mostly names,
    // to a key whose commands echo; no timer runs, so an input runs the same each time.
    static let ctaphid = FuzzTarget(
        name: "ctaphid", maximumSize: 8192, words: [0xFFFF_FFFF, 1, 2, 7609, 7610, 57, 59],
        tokens: [[0xFF, 0xFF, 0xFF, 0xFF, 0x86, 0x00, 0x08], [0, 0, 0, 1, 0x90], [0, 0, 0, 1, 0x91]],
        seeds: ctaphidSeeds
    ) { buffer in
        var input = FuzzInput(buffer)
        let device = CTAPHIDDevice(
            handler: FakeCommandHandler(),
            time: SecurityKeyTime(now: { .zero }, sleep: { _ in throw CancellationError() }), firstChannel: 1)
        device.connect { report in
            if report.count != CTAPHIDDevice.reportLength { fatalError("a report of \(report.count) bytes") }
        }
        while !input.isExhausted {
            let channel: [UInt8] =
                switch input.choice(4) {
                case 0: [0xFF, 0xFF, 0xFF, 0xFF]
                case 1: [0, 0, 0, 1]
                case 2: [0, 0, 0, 2]
                default: input.bytes(upTo: 4)
                }
            device.receive(Data(channel + input.bytes(upTo: 60)))
            if input.flag() { device.reset() }
        }
        device.settle()
        for _ in 0..<10_000 where device.isRunning {
            usleep(100)
        }
        device.stop()
    }

    // The CBOR decoder against bytes in CTAP's canonical form or not: what it takes, the encoder writes back as it
    // came (CTAP 2.1, 8).
    static let cbor = FuzzTarget(
        name: "ctap-cbor", maximumSize: 4096, words: [23, 24, 255, 256, 65535, 65536],
        tokens: [[0x63, 0x61, 0x6C, 0x67], [0x64, 0x74, 0x79, 0x70, 0x65], [0x9F], [0xBF], [0xFF]], seeds: cborSeeds
    ) { buffer in
        let bytes = Data(buffer)
        guard let value = try? CBORDecoder.decode(bytes) else { return }
        if CBOREncoder.encode(value) != bytes { fatalError("a decoded item encodes to other bytes") }
        guard let map = value.map else { return }
        _ = try? CTAPRequest.party(map[2])
        _ = try? CTAPRequest.user(map[3])
        _ = try? CTAPRequest.choosesES256(map[4])
        _ = try? CTAPRequest.descriptors(map[5])
        _ = try? CTAPRequest.options(map[7])
        _ = try? COSE.agreementKey(map[3])
        _ = try? HMACSecret.request(map[4])
    }

    // CTAP commands, each a command byte and the input's CBOR, to an authenticator whose person answers from the
    // input, and whose questions time out at once past those answers.
    static let commands = FuzzTarget(
        name: "ctap-commands", maximumSize: 4096, words: [1, 2, 4, 6, 7, 8, 10, 11], seeds: commandSeeds
    ) { buffer in
        var input = FuzzInput(buffer)
        let answers: [SecurityKeyAnswer] = [.confirmed(account: nil), .confirmed(account: 1), .declined, .notVerified]
        let consent = FakeSecurityKeyConsent((0..<8).map { _ in answers[input.choice(answers.count)] })
        guard
            let key = try? SecurityKeyAuthenticator(
                machine: "fuzz", enclave: FakeSecureEnclave(), consent: consent, storage: FakeSecurityKeyStorage(),
                time: SecurityKeyTime(now: { .zero }, sleep: { _ in try await Task.sleep(for: .milliseconds(1)) }))
        else { fatalError("the authenticator did not start") }
        while !input.isExhausted {
            let request = Data([input.byte()] + input.bytes(upTo: 4096))
            let done = DispatchSemaphore(value: 0)
            let response = Response()
            Task {
                let answer = await key.handle(request) { _ in }
                response.data.withLock { $0 = answer }
                done.signal()
            }
            done.wait()
            let status = response.data.withLock { $0 }
            guard let code = status.first, CTAPStatus(rawValue: code) != nil else {
                fatalError("a response without a known status")
            }
            if code == 0, status.count > 1, (try? CBORDecoder.decode(status.dropFirst())) == nil {
                fatalError("a response whose CBOR does not decode")
            }
        }
    }

    final class Response: Sendable {
        let data = Mutex(Data())
    }

    // MARK: - Seeds

    // A report as the target reads one: the channel's choice, then the rest of its 64 bytes, then no reset.
    private static func report(_ channel: UInt8, _ rest: [UInt8]) -> [UInt8] {
        [channel, 60, 0] + Array((rest + [UInt8](repeating: 0, count: 60)).prefix(60)) + [0]
    }

    static let ctaphidSeeds: [FuzzSeed] = {
        let initialize = report(0, [0x86, 0, 8, 1, 2, 3, 4, 5, 6, 7, 8])
        return [
            FuzzSeed("init", initialize),
            FuzzSeed(
                "init-ping",
                initialize + report(1, [0x81, 0, 100] + Array(repeating: 7, count: 57))
                    + report(1, [0x00] + Array(repeating: 7, count: 43))),
            FuzzSeed("init-cbor", initialize + report(1, [0x90, 0, 1, 0x04]) + report(1, [0x91, 0, 0])),
            FuzzSeed("sequence", initialize + report(1, [0x81, 0, 100]) + report(1, [0x05])),
        ]
    }()

    static let cborSeeds: [FuzzSeed] = [
        FuzzSeed("make-credential", [UInt8](CBORTests.makeCredential)),
        FuzzSeed(
            "get-assertion",
            [UInt8](CBOREncoder.encode(SecurityKeyHarness.getAssertion(allowed: [Data(count: 32)])))),
        FuzzSeed("rfc-examples", [UInt8](hex("a56161614161626142616361436164614461656145"))),
        FuzzSeed("nested", [UInt8](hex("a101a102a103a10400"))),
    ]

    static let commandSeeds: [FuzzSeed] = {
        func command(_ code: UInt8, _ parameters: CBOR?) -> [UInt8] {
            let body = [UInt8](parameters.map(CBOREncoder.encode) ?? Data())
            return [code] + [UInt8(body.count & 0xFF), UInt8(body.count >> 8)] + body
        }
        let answers: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0]
        return [
            FuzzSeed("info", answers + command(0x04, nil)),
            FuzzSeed(
                "register-sign-in",
                answers + command(0x01, SecurityKeyHarness.makeCredential())
                    + command(0x02, SecurityKeyHarness.getAssertion(uv: true))),
            FuzzSeed("key-agreement", answers + command(0x06, CBOR.map([(1, 2), (2, 2)]))),
            FuzzSeed("manage", answers + command(0x0A, CBOR.map([(1, 1), (3, 2), (4, .bytes(Data(count: 32)))]))),
            FuzzSeed("reset-select", answers + command(0x07, nil) + command(0x0B, nil) + command(0x08, nil)),
        ]
    }()
}

// Each target in a child of its own, at most OSMATES_FUZZ_JOBS at once; `make test` runs it after the unit tests.
@Suite struct SecurityKeyFuzzTests {
    @Test(
        .timeLimit(.minutes(FuzzCampaign.timeLimitMinutes(of: SecurityKeyFuzzTargets.names))),
        arguments: SecurityKeyFuzzTargets.names)
    func survives(_ name: String) async throws {
        guard let campaign = try FuzzCampaign.make(for: SecurityKeyFuzzTargets.named(name)) else { return }
        let survived = await FuzzCampaign.slots.run {
            await #expect(processExitsWith: .success) { [campaign = campaign as FuzzCampaign] in
                FuzzRunner.run(SecurityKeyFuzzTargets.named(campaign.target), campaign)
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
        guard let (name, file) = FuzzCampaign.replay, SecurityKeyFuzzTargets.names.contains(name) else { return }
        try FuzzRunner.replay(SecurityKeyFuzzTargets.named(name), file: file)
    }

    @Test(.enabled(if: FuzzCampaign.writesSeeds)) func writesSeeds() throws {
        for target in SecurityKeyFuzzTargets.all {
            try FuzzCorpus.write(target.seeds, of: target.name)
        }
    }

    @Test func everyTargetHasACorpus() throws {
        for name in SecurityKeyFuzzTargets.names {
            #expect(try !FuzzCorpus.inputs(of: name).isEmpty, "\(name)")
        }
    }

    @Test func everyCorpusHasATarget() throws {
        #expect(FuzzCorpus.suites["SecurityKeyFuzzTests"] == SecurityKeyFuzzTargets.names)
        #expect(try FuzzCorpus.orphans() == [])
    }
}
