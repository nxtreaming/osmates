import OSMatesApplication
import OSMatesPresentation
import SwiftUI

// The sheet's model, with the selection as its machine; OSMatesApp composes the collector (ADR-0100 point 14).
struct DiagnosticsFactory {
    let collector: DiagnosticsCollector
    let write: @Sendable (URL, Data) throws -> Void

    // The model holds the machine by the identifier the first plan gives this name.
    @MainActor
    func model(machine: String?) -> DiagnosticsModel {
        DiagnosticsModel(collector: collector, selecting: machine, write: write)
    }
}

extension EnvironmentValues {
    @Entry var diagnostics: DiagnosticsFactory?
}
