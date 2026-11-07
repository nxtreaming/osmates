import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import SwiftUI

// A destination applies what LibraryNavigation asked of it once it shows (ADR-0155).
struct LibraryDestination: View {
    @Environment(LibraryNavigation.self) private var navigation
    @Environment(ActivityModel.self) private var activity
    @Environment(RecordingsModel.self) private var recordings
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
            ActivityView()
                .onChange(of: navigation.requests[.activity], initial: true) {
                    if case .machine(let machine) = navigation.take(.activity) {
                        activity.show(machine: machine)
                    }
                }
        case .destination(.recordings):
            RecordingsView()
                .onChange(of: navigation.requests[.recordings], initial: true) {
                    switch navigation.take(.recordings) {
                    case .machine(let machine):
                        recordings.opened = nil
                        recordings.machine = machine
                    case .recording(let id, _):
                        recordings.opened = id
                    case nil:
                        break
                    }
                }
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
