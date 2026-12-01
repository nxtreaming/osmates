import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

struct IntegrationBaseTests {
    typealias Kind = IntegrationBase.Kind
    typealias Machine = IntegrationBase.LibraryMachine

    // A library machine of the kind's system and account.
    static func machine(
        _ id: String, _ name: String, _ kind: Kind, system: GuestOperatingSystem? = nil, user: String? = nil,
        origin: String? = nil, isRunning: Bool = false, hasManifest: Bool = true
    ) -> Machine {
        Machine(
            id: id, name: name, system: system ?? kind.system, user: user ?? kind.account ?? "ngoquocdat",
            origin: origin, isRunning: isRunning, hasManifest: hasManifest)
    }

    @Test(arguments: [Kind.windows, .macOS]) func choosesABase(kind: Kind) {
        let inputs = "this tree's inputs"
        let name = IntegrationBase.name(kind, for: inputs)
        #expect(IntegrationBase.isBaseName(name, kind: kind))
        let choice = { (candidates: [IntegrationBase.Candidate<String>]) in
            IntegrationBase.choice(for: inputs, among: candidates, name: name)
        }
        let fresh = IntegrationBase.Candidate(name: name, inputs: inputs, reasons: [])
        #expect(choice([fresh]) == .reuse(name))

        let started = IntegrationBase.Candidate(name: name, inputs: inputs, reasons: ["started"])
        #expect(choice([started]) == .make(name, replacing: true))
        let unfinished = IntegrationBase.Candidate<String>(name: name, inputs: nil, reasons: ["no manifest"])
        #expect(choice([unfinished]) == .make(name, replacing: true))

        var runningClone = started
        runningClone.runningClones = ["my-clone"]
        #expect(choice([runningClone]) == .refuse(name, running: "my-clone"))
        var runningBase = started
        runningBase.isRunning = true
        #expect(choice([runningBase]) == .refuse(name, running: name))
        var justStarted = fresh
        justStarted.isRunning = true
        #expect(choice([justStarted]) == .refuse(name, running: name))
        #expect(choice([]) == .make(name, replacing: false))

        let other = "other inputs"
        let older = IntegrationBase.Candidate(
            name: IntegrationBase.name(kind, for: other), inputs: other, reasons: ["other inputs"])
        #expect(choice([older]) == .make(name, replacing: false))
    }

    @Test func keepsOneBase() {
        for kind in [Kind.windows, .macOS] {
            let base = { (suffix: String) in kind.prefix + suffix }
            let machines = [
                Self.machine("1", base("3f2a9c1"), kind),
                Self.machine("2", base("0000001"), kind),
                Self.machine("3", base("0000002"), kind),
                Self.machine("4", "it-ab12cd", kind, origin: "3", isRunning: true),
                Self.machine("5", base("0000003"), kind, hasManifest: false),
                Self.machine("6", base("0000004"), kind, isRunning: true),
                Self.machine("7", "my-clone", kind, origin: "2"),
                Self.machine("8", base("office"), kind),
                Self.machine("9", base("3F2A9C1"), kind),
                Self.machine("10", base("0000005"), kind, origin: "1"),
                Self.machine("11", base("0000006"), kind, user: "someone"),
                Self.machine("12", base("0000007"), kind, system: .linux),
                Self.machine("13", "windev", kind, user: "ngoquocdat", hasManifest: false),
            ]

            let retention = IntegrationBase.retention(of: machines, current: base("3f2a9c1"), kind: kind)

            // A Windows base has the suite's account and an unfinished one goes; a macOS base has the Mac user's, so
            // one without a manifest stays.
            if kind == .windows {
                #expect(retention.kept == [base("3f2a9c1"), base("0000002"), base("0000004")])
                #expect(retention.deleted == [base("0000001"), base("0000003")])
                #expect(retention.withoutManifest.isEmpty)
            } else {
                #expect(retention.kept == [base("3f2a9c1"), base("0000002"), base("0000003"), base("0000004")])
                #expect(retention.deleted == [base("0000001"), base("0000006")])
                #expect(retention.withoutManifest == [base("0000003")])
            }
            #expect(!machines[12].isBase(kind) && !machines[12].isUnfinishedBase(kind))
            #expect(machines[4].isUnfinishedBase(kind) && !machines[4].isBase(kind))
        }
    }

    @Test func keepsEachSystemsBasesApart() {
        let machines = [
            Machine(id: "1", name: "winbase-0000001", system: .windows, user: "osmates"),
            Machine(id: "2", name: "macbase-0000001", system: .macOS, user: "ngoquocdat", origin: "9"),
            Machine(id: "3", name: "macbase-0000002", system: .windows, user: "osmates"),
            Machine(id: "4", name: "macbase-0000003", system: .macOS, user: "ngoquocdat"),
            Machine(id: "5", name: "winbase-0000002", system: .macOS, user: "ngoquocdat"),
            Machine(id: "6", name: "macbase-office", system: .macOS, user: "ngoquocdat"),
            Machine(id: "9", name: "macbase-0000009", system: .macOS, user: "ngoquocdat"),
        ]

        let macOS = IntegrationBase.retention(of: machines, current: "macbase-0000009", kind: .macOS)
        #expect(macOS.kept == ["macbase-0000009"])
        #expect(macOS.deleted == ["macbase-0000003"])
        let windows = IntegrationBase.retention(of: machines, current: "winbase-0000009", kind: .windows)
        #expect(windows.kept.isEmpty)
        #expect(windows.deleted == ["winbase-0000001"])

        #expect(!machines[5].isBase(.macOS) && !machines[5].isUnfinishedBase(.macOS))
        #expect(!IntegrationBase.isBaseName("winbase-0000001", kind: .macOS))
        #expect(!IntegrationBase.isBaseName("macbase-0000001", kind: .windows))
    }

    @Test func keepsAMacOSMachineWithoutAManifest() {
        let machines = [
            Machine(id: "1", name: "macbase-1234567", system: .macOS, user: "ngoquocdat", hasManifest: false),
            Machine(id: "2", name: "winbase-1234567", system: .windows, user: "osmates", hasManifest: false),
        ]

        let macOS = IntegrationBase.retention(of: machines, current: "macbase-7654321", kind: .macOS)
        #expect(macOS.kept == ["macbase-1234567"])
        #expect(macOS.withoutManifest == ["macbase-1234567"])
        #expect(macOS.deleted.isEmpty)
        let windows = IntegrationBase.retention(of: machines, current: "winbase-7654321", kind: .windows)
        #expect(windows.deleted == ["winbase-1234567"])
        #expect(windows.kept.isEmpty && windows.withoutManifest.isEmpty)
    }
}
