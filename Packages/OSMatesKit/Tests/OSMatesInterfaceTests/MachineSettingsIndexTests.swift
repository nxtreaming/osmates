import Foundation
import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import Testing

@testable import OSMatesInterface

// Machine Settings' index against what each pane draws, for every kind of machine and state the fixtures make
// (ADR-0219): a pane reports the entries the predicate shows for its machine, an entry with no mark or a mark the
// predicate hides fails, and so does a setting outside an entry. A pane the machine doesn't show has no entry shown.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MachineSettingsIndexTests {
    @Test(arguments: MachineSettingsFixtures.State.Kind.allCases)
    func eachPaneReportsWhatItsMachineShows(_ kind: MachineSettingsFixtures.State.Kind) async throws {
        let state = try await MachineSettingsFixtures.state(kind)
        let model = state.model
        for pane in MachineSettingsPane.allCases {
            let shown = Self.shown(on: pane, by: model)
            guard pane.isShown(by: model) else {
                #expect(shown.isEmpty, "\(state.name): \(pane) is hidden and shows \(shown)")
                continue
            }
            let report = try await IndexReport<MachineSettingsItem>.drawn(
                state.environment(AnyView(MachineSettingsFixtures.pane(pane, of: model))))
            #expect(report.items == shown, "\(state.name): \(pane) draws \(report.items), shows \(shown)")
            #expect(report.outside.isEmpty, "\(state.name): \(pane) has \(report.outside.count) settings in no entry")
            #expect(
                report.sharedToggles.isEmpty,
                "\(state.name): \(pane): \(report.sharedToggles) cover more than one toggle")
            #expect(!report.items.isEmpty, "\(state.name): \(pane) shows no setting")
        }
    }

    // Each state's panes draw what they show, so every entry is drawn once some state shows it.
    @Test func everyEntryIsShownInSomeState() async throws {
        var shown: Set<MachineSettingsItem> = []
        for kind in MachineSettingsFixtures.State.Kind.allCases {
            let model = try await MachineSettingsFixtures.state(kind).model
            for pane in MachineSettingsPane.allCases where pane.isShown(by: model) {
                shown.formUnion(Self.shown(on: pane, by: model))
            }
        }
        #expect(
            shown == Set(MachineSettingsItem.allCases),
            "no fixture shows \(Set(MachineSettingsItem.allCases).subtracting(shown))")
    }

    static func shown(on pane: MachineSettingsPane, by model: MachineSettingsModel) -> Set<MachineSettingsItem> {
        Set(
            MachineSettingsItem.allCases.filter {
                $0.pane == pane && $0.isShown(by: model, screen: MachineSettingsFixtures.screen)
            })
    }
}
