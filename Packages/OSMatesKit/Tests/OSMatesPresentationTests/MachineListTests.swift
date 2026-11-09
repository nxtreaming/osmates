import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Testing

// Machines in one order, found by one search, and picked from one list of every machine the trail knows (ADR-0047,
// ADR-0107).
@Suite struct MachineOrderTests {
    struct Named {
        var name: String
        var id: VirtualMachineID
    }

    @Test func namesSortAsFinderSortsThem() {
        let names = ["dev-10", "Dev-2", "alpha", "dev-1", "zeta"]
        let machines = names.map { Named(name: $0, id: VirtualMachineID()) }
        #expect(
            MachineOrder.sorted(machines, name: \.name, id: \.id).map(\.name) == [
                "alpha", "dev-1", "Dev-2", "dev-10", "zeta",
            ])
    }

    // Two machines named alike keep one order, whichever order they come in.
    @Test func theIdentifierBreaksATie() throws {
        let low = try #require(VirtualMachineID("00000000-0000-0000-0000-000000000001"))
        let high = try #require(VirtualMachineID("00000000-0000-0000-0000-000000000002"))
        let machines = [Named(name: "dev", id: high), Named(name: "dev", id: low)]
        let forward = MachineOrder.sorted(machines, name: \.name, id: \.id).map(\.id)
        let backward = MachineOrder.sorted(machines.reversed(), name: \.name, id: \.id).map(\.id)
        #expect(forward == [low, high] && backward == forward)
    }

    @Test func theLibraryAndTheMenuBarExtraShareIt() {
        let machines = ["web-10", "web-9", "db"].map { name in
            ListedMachine(
                status: VirtualMachineStatus(id: VirtualMachineID(), name: name, state: .stopped),
                configuration: MachineConfiguration(
                    name: name, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
                    account: GuestAccount(user: "ana")))
        }
        let items = LibraryEntry.items(from: LibraryListing(machines: machines, creations: []), templates: [])
        #expect(items.map(\.name) == ["db", "web-9", "web-10"])
        let content = MenuBarContent(items: items.reversed(), isLoaded: true, isUnreachable: false, isUpdating: false)
        #expect(content.startable.map(\.name) == ["db", "web-9", "web-10"])
    }
}

@Suite struct SearchQueryTests {
    @Test func everyWordIsInSomeField() {
        let query = SearchQuery("  ubu   run ")
        #expect(query.words == ["ubu", "run"])
        #expect(query.matches(["ubuntu", "Running"]))
        #expect(!query.matches(["ubuntu", "Stopped"]))
        #expect(SearchQuery("").isEmpty && SearchQuery(" \t").matches([]))
    }

    @Test func caseAndDiacriticsDoNotMatter() {
        #expect(SearchQuery("CAFE").matches(["café-builder"]))
        #expect(SearchQuery("résumé").matches(["Resume"]))
    }

    @Test func aFieldTheRowDoesNotShowMatchesNothing() {
        #expect(!SearchQuery("linux").matches([nil, "dev"]))
    }

    // The row names the system when the machine has no title, as one from another app or a spec file has.
    @Test func theLibraryFindsTheSystemItsRowNames() throws {
        let entry = try #require(MachineScenario(state: .running, system: .windows).entry)
        #expect(entry.systemTitle == nil)
        #expect(entry.matches("windows", statusText: { _ in "Running" }))
        #expect(entry.matches("WIN run", statusText: { _ in "Running" }))
        #expect(!entry.matches("linux", statusText: { _ in "Running" }))
    }

    // A machine osmatesd does not describe, as a spec file's, has "Unknown system" in its row, in the app's words.
    @Test func theLibraryFindsTheWordsOfAnUnknownSystem() throws {
        let entry = try #require(MachineScenario(state: .running, origin: .specFile).entry)
        #expect(entry.system == nil && entry.systemTitle == nil)
        let systemText: (GuestOperatingSystem?) -> String = { $0?.rawValue ?? "Unknown system" }
        #expect(entry.matches("unknown system", statusText: { _ in "Running" }, systemText: systemText))
        #expect(entry.matches("unkn run", statusText: { _ in "Running" }, systemText: systemText))
        for other in ["linux", "windows", "macos"] {
            #expect(!entry.matches(other, statusText: { _ in "Running" }, systemText: systemText), "\(other)")
        }
        let known = try #require(MachineScenario(state: .running, system: .windows).entry)
        #expect(!known.matches("unknown", statusText: { _ in "Running" }, systemText: systemText))
    }

    @Test func theLibraryFindsTheAgentThatUsesAMachine() throws {
        let entry = try #require(MachineScenario(state: .running, agent: .driving).entry)
        #expect(entry.matches("claude", statusText: { _ in "Running" }))
        #expect(entry.matches("dev", statusText: { _ in "" }))
        #expect(!entry.matches("codex", statusText: { _ in "Running" }))
    }
}

@Suite struct FormatsTests {
    static let english = Locale(identifier: "en_US")
    static let utc = TimeZone(identifier: "UTC") ?? .gmt

    @Test func memoryInBinaryUnitsAndFilesAsFinderCountsThem() {
        #expect(Formats.size(8 << 30, locale: Self.english) == "8 GB")
        #expect(Formats.size(512 << 20, locale: Self.english) == "512 MB")
        #expect(Formats.fileSize(8_000_000_000, locale: Self.english) == "8 GB")
        #expect(Formats.fileSize(1_500_000, locale: Self.english) == "1.5 MB")
        #expect(!Formats.fileSize(UInt64.max, locale: Self.english).isEmpty, "clamped to the largest count")
    }

    // What a memory or disk field shows reads back as the same size.
    @Test func aSizeFieldReadsBackWhatItShows() {
        #expect(Formats.sizeField(8 << 30) == "8")
        #expect(Formats.sizeField(3 << 29) == "1.50")
        #expect(Formats.sizeField(2049 << 20) == "2.001")
        for bytes: UInt64 in [8 << 30, 3 << 29, 96 << 30, 512 << 20, 1 << 20, 2049 << 20, 4097 << 20, 65_535 << 20] {
            #expect(Formats.size(parsing: Formats.sizeField(bytes)) == bytes, "\(bytes)")
        }
    }

    static let typed: [(String, UInt64)] = [
        ("8", 8 << 30), ("8 GB", 8 << 30), ("8gib", 8 << 30), ("1.5g", 3 << 29), ("512 MB", 512 << 20),
        (" 512m ", 512 << 20), ("0.001", 1 << 20),
    ]

    @Test(arguments: typed)
    func readsTheSizeAPersonTypes(_ text: String, _ bytes: UInt64) {
        #expect(Formats.size(parsing: text) == bytes)
    }

    @Test(arguments: ["", "0", "-1", "GB", "eight", "nan", "inf", "0.0001", "1e30"])
    func refusesWhatIsNotASize(_ text: String) {
        #expect(Formats.size(parsing: text) == nil)
    }

    @Test func datesTimesDurationsAndPercents() {
        // ICU puts a narrow no-break space before AM.
        func spaced(_ text: String) -> String { text.replacingOccurrences(of: "\u{202F}", with: " ") }
        let date = Date(timeIntervalSince1970: 1_793_000_000)
        #expect(spaced(Formats.precise(date, locale: Self.english, timeZone: Self.utc)) == "Oct 26, 2026 at 7:33 AM")
        #expect(spaced(Formats.time(date, locale: Self.english, timeZone: Self.utc)) == "7:33 AM")
        #expect(Formats.relative(.now.addingTimeInterval(-3 * 86_400), locale: Self.english) == "3 days ago")
        #expect(Formats.duration(.seconds(3_725), locale: Self.english) == "1 hr, 2 min, 5 sec")
        #expect(Formats.percent(0.347, locale: Self.english) == "35%")
        #expect(Formats.power(3.14159, locale: Self.english) == "3.1 W")
    }
}

@Suite struct MachineFilterTests {
    @Test func everyMachineThenTheLibrarysThenTheOnesOnlyTheTrailKnows() throws {
        let dev = VirtualMachineID()
        let web = VirtualMachineID()
        let gone = VirtualMachineID()
        let clone = VirtualMachineID()
        let elsewhere = VirtualMachineID()
        let filter = MachineFilter(
            library: [(id: web, name: "web-10"), (id: dev, name: "dev")],
            audited: [
                AuditedMachine(id: clone, names: ["dev-clone-1"], isEphemeral: true, deleted: "2026-11-02"),
                AuditedMachine(id: dev, names: ["dev", "old-dev"]),
                AuditedMachine(id: gone, names: ["build"], deleted: "2026-11-01"),
                AuditedMachine(id: elsewhere, names: ["ci"]),
            ])
        let machines = filter.choices.compactMap { choice -> MachineFilter.Machine? in
            if case .machine(let machine) = choice { machine } else { nil }
        }
        #expect(filter.choices.first == .all)
        #expect(machines.map(\.id) == [dev, web, gone, elsewhere, clone])
        #expect(machines.map(\.name) == ["dev", "web-10", "build", "ci", "dev-clone-1"])
        #expect(machines.first?.names == ["dev", "old-dev"], "the names the trail recorded too")
        #expect(machines.map(\.kind) == [.library, .library, .deleted, .elsewhere, .deleted])
    }

    @Test func aThrowawayCloneThatLivesIsTemporary() {
        let clone = VirtualMachineID()
        let filter = MachineFilter(library: [], audited: [AuditedMachine(id: clone, names: ["c"], isEphemeral: true)])
        #expect(filter.choice(for: clone) == .machine(MachineFilter.Machine(id: clone, names: ["c"], kind: .temporary)))
    }

    @Test func aChoiceStaysOnAMachineNoLongerListed() {
        let filter = MachineFilter(library: [], audited: [])
        let unknown = VirtualMachineID()
        #expect(filter.choice(for: nil) == .all)
        #expect(filter.choice(for: unknown).id == unknown)
    }
}
