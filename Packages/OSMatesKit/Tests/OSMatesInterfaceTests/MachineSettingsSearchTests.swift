import Foundation
import OSMatesDomain
import OSMatesPresentation
import Testing

@testable import OSMatesInterface

// Machine Settings' search over what a machine shows, in US English (ADR-0219).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MachineSettingsSearchTests {
    let fixtures = MachineSettingsFixtures()

    private func search(_ machine: MachineConfiguration) async throws -> SettingsSearch<MachineSettingsItem> {
        MachineSettingsItem.search(
            of: try await fixtures.model(machine), screen: MachineSettingsFixtures.screen,
            locale: Locale(identifier: "en_US"))
    }

    private func found(_ query: String, in search: SettingsSearch<MachineSettingsItem>) -> [MachineSettingsItem] {
        search.results(for: query).flatMap(\.items)
    }

    @Test func everyPaneHasEntriesInSidebarOrder() {
        let panes = MachineSettingsItem.allCases.map(\.pane)
        #expect(Set(panes) == Set(MachineSettingsPane.allCases))
        #expect(panes == panes.sorted { $0.index < $1.index })
        #expect(Set(MachineSettingsItem.allCases.map(\.rawValue)).count == MachineSettingsItem.allCases.count)
        #expect(
            Set(MachineSettingsItem.allCases.map { String(localized: $0.title) }).count
                == MachineSettingsItem.allCases.count)
    }

    // Dat's example.
    @Test func awakeFindsKeepThisMacAwake() async throws {
        let search = try await search(try await fixtures.debian())
        #expect(search.results(for: "awake").map(\.pane) == [.power])
        #expect(found("awake", in: search) == [.keepMacAwake])
    }

    @Test func aSettingIsFoundOnlyWhereTheMachineHasIt() async throws {
        let linux = try await search(try await fixtures.debian())
        let windows = try await search(try await fixtures.windows())
        #expect(found("rosetta", in: linux) == [.rosetta])
        #expect(found("rosetta", in: windows).isEmpty)
        #expect(found("mic", in: windows) == [.microphone])
        #expect(found("mic", in: linux).isEmpty)
    }

    @Test func aPaneNameListsAllItHolds() async throws {
        let search = try await search(try await fixtures.debian())
        #expect(found("power", in: search) == [.keepMacAwake, .startAtLogin, .watchdog])
        #expect(found("power login", in: search) == [.startAtLogin])
    }

    // Network Access names GitHub; once the allowlist is on, so does its preset, and a preset's hosts find it.
    @Test func presetsAreFoundOnceTheAllowlistIsOn() async throws {
        let open = try await search(try await fixtures.debian())
        #expect(found("github", in: open) == [.networkAccess])
        #expect(found("npm", in: open).isEmpty)
        let limited = try await search(try await fixtures.networked("lab"))
        #expect(found("github", in: limited) == [.networkAccess, .gitHub])
        #expect(found("npm", in: limited) == [.packageRegistries])
        #expect(found("anthropic", in: limited) == [.modelAPIs])
    }

    @Test func nothingIsFoundForAnUnknownWord() async throws {
        let search = try await search(try await fixtures.debian())
        #expect(search.results(for: "zzz").isEmpty)
        #expect(search.results(for: " ").isEmpty)
    }

    // "wake" is inside "Awake", which doesn't count.
    @Test func aWordMatchesWordBeginningsOnly() async throws {
        let search = try await search(try await fixtures.debian())
        #expect(found("wake", in: search).isEmpty)
        #expect(found("RAM", in: search) == [.memory])
    }

    @Test func resultsComeInPaneOrder() async throws {
        let results = try await search(try await fixtures.debian()).results(for: "memory")
        #expect(results.map(\.pane) == [.hardware, .snapshots])
        #expect(results.map(\.items) == [[.memory], [.snapshotsIncludeMemory]])
    }
}

extension MachineSettingsPane {
    fileprivate var index: Int {
        Self.allCases.firstIndex(of: self) ?? 0
    }
}
