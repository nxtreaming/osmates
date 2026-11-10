import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import SwiftUI

// Machine Settings > Agents asks for one machine's credentials (ADR-0155).
struct LibraryCredentials: View {
    @Environment(CredentialsModel.self) private var model
    @Environment(LibraryModel.self) private var library
    @Environment(LibraryNavigation.self) private var navigation

    var body: some View {
        CredentialsView(model: model, machines: machines)
            .task { await model.follow() }
            .onChange(of: navigation.requests[.credentials], initial: true) {
                if case .machine(let machine) = navigation.take(.credentials) {
                    model.machine = machine
                }
            }
    }

    // Only a library machine holds grants; a template never changes.
    private var machines: [(id: VirtualMachineID, name: String)] {
        library.items.filter { $0.isInLibrary && !$0.isCreation && !$0.isTemporary && !$0.isTemplate }.map {
            (id: $0.id, name: $0.name)
        }
    }
}
