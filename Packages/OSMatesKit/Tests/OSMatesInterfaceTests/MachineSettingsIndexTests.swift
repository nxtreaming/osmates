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
@Suite(.serialized, .timeLimit(.minutes(10)))
struct MachineSettingsIndexTests {
    @Test func eachPaneReportsWhatItsMachineShows() async throws {
        let screen = MachineSettingsFixtures.screen
        var reported: Set<MachineSettingsItem> = []
        for state in try await MachineSettingsFixtures.states() {
            let model = state.model
            for pane in MachineSettingsPane.allCases {
                let shown = Set(
                    MachineSettingsItem.allCases.filter { $0.pane == pane && $0.isShown(by: model, screen: screen) })
                guard pane.isShown(by: model) else {
                    #expect(shown.isEmpty, "\(state.name): \(pane) is hidden and shows \(shown)")
                    continue
                }
                let report = try await IndexReport<MachineSettingsItem>.drawn(
                    state.environment(AnyView(MachineSettingsFixtures.pane(pane, of: model))))
                reported.formUnion(report.items)
                #expect(report.items == shown, "\(state.name): \(pane) draws \(report.items), shows \(shown)")
                #expect(
                    report.outside.isEmpty, "\(state.name): \(pane) has \(report.outside.count) settings in no entry")
                #expect(
                    report.sharedToggles.isEmpty,
                    "\(state.name): \(pane): \(report.sharedToggles) cover more than one toggle")
                #expect(!report.items.isEmpty, "\(state.name): \(pane) shows no setting")
            }
        }
        #expect(
            reported == Set(MachineSettingsItem.allCases),
            "no fixture shows \(Set(MachineSettingsItem.allCases).subtracting(reported))")
    }
}
