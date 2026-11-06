import Foundation
import OSMatesDomain
import Observation

// One per app, so a window or menu can ask before the library window opens (ADR-0155).
@MainActor
@Observable
public final class LibraryNavigation {
    public enum MachineView: String, CaseIterable, Hashable, Sendable {
        case overview, snapshots
    }

    public enum Request: Hashable, Sendable {
        // nil is every machine.
        case machine(VirtualMachineID?)
        case recording(RecordingID, step: Int?)
    }

    // The user's defaults: a scene's storage did not come back after a quit (probe P2).
    public static let selectionKey = "LibrarySelection"
    public static let machineViewKey = "LibraryMachineView"
    public static let inspectorKey = "LibraryInspectorShown"

    public let library: LibraryModel
    public var machineView: MachineView = .overview
    public var isInspectorShown = true
    // For Permissions and Apps, whose models keep no search of their own.
    public var destinationSearch = ""
    public private(set) var requests: [SidebarItem: Request] = [:]

    public init(library: LibraryModel) {
        self.library = library
    }

    public var selection: SidebarItem? {
        get { library.selection.map(SidebarItem.machine) ?? library.destination }
        set {
            let left = scope
            if let id = newValue?.machine {
                library.selection = id
            } else {
                library.selection = nil
                library.destination = newValue
            }
            // A scope's search goes with it: the machines' would keep hiding the sidebar's rows while the field edits
            // another destination's (probe P2).
            if scope != left {
                library.searchText = ""
                destinationSearch = ""
            }
        }
    }

    // What the window's one search field filters; with nothing selected, the sidebar's machines.
    public var scope: SidebarItem.Scope {
        selection?.scope ?? .machines
    }

    // Once at launch, before anything asks: the window opening later must not undo a request.
    public func restore(from defaults: UserDefaults) {
        selection = defaults.string(forKey: Self.selectionKey).flatMap(SidebarItem.init(rawValue:))
        machineView = defaults.string(forKey: Self.machineViewKey).flatMap(MachineView.init(rawValue:)) ?? .overview
        isInspectorShown = defaults.object(forKey: Self.inspectorKey) == nil || defaults.bool(forKey: Self.inspectorKey)
    }

    public func show(_ item: SidebarItem, machine: VirtualMachineID? = nil) {
        if let id = item.machine {
            show(machine: id)
            return
        }
        if item != .apps {
            requests[item] = .machine(machine)
        }
        selection = item
    }

    public func show(machine id: VirtualMachineID, in view: MachineView? = nil) {
        selection = .machine(id)
        if let view {
            machineView = view
        }
    }

    public func showRecording(_ id: RecordingID, step: Int? = nil) {
        requests[.recordings] = .recording(id, step: step)
        selection = .recordings
    }

    public func take(_ item: SidebarItem) -> Request? {
        requests.removeValue(forKey: item)
    }

    // A connection lost after the load hides the machines too (ADR-0155).
    public func detail(
        updatePending: Bool, serviceRegistered: Bool, remoteMacs: [RemoteMacsModel.Mac] = []
    ) -> LibraryDetail {
        if updatePending { return .updatePending }
        if !serviceRegistered || library.connectionProblem != nil { return .unavailable }
        if !library.isLoaded { return .loading }
        switch selection {
        case .machine(let id)?:
            if let entry = library.item(id) {
                if entry.isCreation { return .creation(entry) }
                // A machine from a spec file has no snapshots.
                return .machine(entry, entry.actions.allows(.showSnapshots) ? machineView : .overview)
            }
        case .remoteMac(let id)?:
            if let mac = remoteMacs.first(where: { $0.id == id }) {
                return .remoteMac(mac)
            }
        case let destination?:
            return .destination(destination)
        case nil:
            break
        }
        if library.items.isEmpty { return .noMachines }
        if library.visibleItems.isEmpty { return .noResults }
        return .noSelection
    }
}

public enum LibraryDetail: Hashable, Sendable {
    case updatePending
    case unavailable
    case loading
    case machine(LibraryEntry, LibraryNavigation.MachineView)
    case creation(LibraryEntry)
    case destination(SidebarItem)
    case remoteMac(RemoteMacsModel.Mac)
    case noMachines
    case noResults
    case noSelection
}
