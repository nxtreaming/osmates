import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import SwiftUI

// A destination applies what LibraryNavigation asked of it once it shows (ADR-0155).
struct LibraryDestination: View {
    @Environment(LibraryNavigation.self) private var navigation
    let detail: LibraryDetail

    var body: some View {
        switch detail {
        case .machine(let entry, let view):
            MachineDetail(entry: entry, view: view)
        case .creation(let entry):
            LibraryCreationDetail(item: entry)
        case .destination(.permissions):
            PermissionsView()
                .onChange(of: navigation.requests[.permissions], initial: true) {
                    // Permissions has no machine filter yet: its request is dropped.
                    _ = navigation.take(.permissions)
                }
        case .destination(.activity):
            LibraryActivity()
        case .destination(.recordings):
            LibraryRecordings()
        case .destination(.apps):
            AppsView()
        default:
            EmptyView()
        }
    }
}

struct MachineDetail: View {
    let entry: LibraryEntry
    let view: LibraryNavigation.MachineView

    var body: some View {
        switch view {
        case .overview:
            LibraryMachineOverview(entry: entry)
                .focusedValue(\.libraryFocusArea, .overview)
        case .snapshots:
            MachineSnapshots(machine: entry.id)
                .focusedValue(\.libraryFocusArea, .snapshots)
        }
    }
}
