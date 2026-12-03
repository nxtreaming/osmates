import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The app gives the views it keeps: its destinations, the update's pending view and the service's buttons (ADR-0155).
public struct LibraryShell<Destination: View, UpdatePending: View, ServiceActions: View>: View {
    @Environment(\.libraryHandlers) private var handlers
    @Binding private var selection: SidebarItem?
    @Binding private var machineView: LibraryNavigation.MachineView
    @Binding private var isInspectorShown: Bool
    @Binding private var columns: NavigationSplitViewVisibility
    @Binding private var search: String
    @FocusState private var searchFocused: Bool
    private let sections: LibrarySections
    private let detail: LibraryDetail
    private let unavailable: LibraryUnavailable
    private let destination: (LibraryDetail) -> Destination
    private let updatePending: () -> UpdatePending
    private let serviceActions: () -> ServiceActions

    public init(
        selection: Binding<SidebarItem?>, machineView: Binding<LibraryNavigation.MachineView>,
        isInspectorShown: Binding<Bool> = .constant(true),
        columns: Binding<NavigationSplitViewVisibility> = .constant(.automatic),
        sections: LibrarySections, detail: LibraryDetail, search: Binding<String>, unavailable: LibraryUnavailable,
        @ViewBuilder destination: @escaping (LibraryDetail) -> Destination,
        @ViewBuilder updatePending: @escaping () -> UpdatePending,
        @ViewBuilder serviceActions: @escaping () -> ServiceActions
    ) {
        _selection = selection
        _machineView = machineView
        _isInspectorShown = isInspectorShown
        _columns = columns
        self.sections = sections
        self.detail = detail
        _search = search
        self.unavailable = unavailable
        self.destination = destination
        self.updatePending = updatePending
        self.serviceActions = serviceActions
    }

    public var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            LibrarySidebar(sections, selection: $selection)
        } detail: {
            detailView
        }
        .navigationTitle(title)
        .navigationSubtitle(subtitle)
        .searchable(
            text: $search, placement: .toolbar, prompt: Text(verbatim: LibraryWords.searchPrompt(scope))
        )
        .searchFocused($searchFocused)
        .focusedSceneValue(\.find, FindAction { searchFocused = true })
        .toolbar { toolbar }
    }

    @ViewBuilder private var detailView: some View {
        switch detail {
        case .updatePending:
            updatePending()
        case .unavailable:
            LibraryUnavailableView(unavailable, actions: serviceActions)
        case .loading:
            ProgressView(LibraryWords.loading)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .machine, .creation, .destination:
            destination(detail)
        case .remoteMac(let mac):
            RemoteMacDetail(mac: mac)
        case .noMachines:
            ContentUnavailableView {
                Label(LibraryWords.noMachines, systemImage: "macwindow.on.rectangle")
            } description: {
                Text(verbatim: LibraryWords.noMachinesDescription)
            } actions: {
                Button(LibraryWords.newMachine) { handlers.newMachine() }
                    .accessibilityIdentifier("library.emptyNewMachine")
            }
        case .noResults:
            ContentUnavailableView.search(text: search)
        case .noSelection:
            ContentUnavailableView(LibraryWords.noMachineSelected, systemImage: "sidebar.left")
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button {
                handlers.newMachine()
            } label: {
                Label(LibraryWords.newMachine, systemImage: "plus")
            }
            .disabled(!handlers.isAvailable)
            .help(String(localized: "Create a machine", bundle: .module))
            .accessibilityIdentifier("toolbar.newMachine")
        }
        if case .machine(let entry, _) = detail {
            ToolbarItem(placement: .principal) {
                Picker(String(localized: "View", bundle: .module), selection: $machineView) {
                    ForEach(LibraryNavigation.MachineView.allCases, id: \.self) { view in
                        Text(verbatim: LibraryWords.title(of: view)).tag(view)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(!entry.actions.allows(.showSnapshots))
                .help(String(localized: "Show the machine’s overview or its snapshots", bundle: .module))
                .accessibilityIdentifier("toolbar.machineView")
            }
            .visibilityPriority(.low)
            LibraryToolbarActions(entry: entry)
        }
        if hasInspector {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    isInspectorShown.toggle()
                } label: {
                    Label(String(localized: "Inspector", bundle: .module), systemImage: "info.circle")
                }
                .help(
                    isInspectorShown
                        ? String(localized: "Hide the inspector", bundle: .module)
                        : String(localized: "Show the inspector", bundle: .module)
                )
                .accessibilityIdentifier("toolbar.inspector")
            }
        }
    }

    // The destinations that have an inspector, which ⌃⌘I and the toolbar's button show and hide.
    private var hasInspector: Bool {
        switch detail {
        case .machine(_, .overview), .destination(.permissions), .destination(.activity): true
        default: false
        }
    }

    private var scope: SidebarItem.Scope {
        selection?.scope ?? .machines
    }

    private var title: String {
        switch detail {
        case .machine(let entry, _), .creation(let entry): entry.name
        case .destination(let item): LibraryWords.title(of: item) ?? ""
        case .remoteMac(let mac): mac.name
        default: "OSMates"
        }
    }

    private var subtitle: String {
        switch detail {
        case .machine(let entry, _), .creation(let entry): LibraryWords.status(of: entry)
        default: ""
        }
    }
}

private struct LibraryToolbarActions: ToolbarContent {
    @Environment(\.libraryHandlers) private var handlers
    let entry: LibraryEntry

    var body: some ToolbarContent {
        let items = handlers.items(of: entry, in: .libraryToolbar).joined()
        ForEach(Array(items)) { item in
            ToolbarItem(placement: .primaryAction) {
                Button {
                    handlers.perform(item.action, entry)
                } label: {
                    Label(item.action.title, systemImage: item.action.symbolName)
                }
                .disabled(!item.isEnabled || !handlers.isAvailable)
                .help(item.action.help)
                .accessibilityIdentifier("toolbar.\(item.action.rawValue)")
            }
            .visibilityPriority(Self.keeps(item.action) ? .high : .low)
        }
    }

    // What stays out of the overflow when the toolbar is narrow.
    private static func keeps(_ action: MachineAction) -> Bool {
        switch action {
        case .start, .resume, .shutDown, .forceStop, .takeControl, .resumeAgent: true
        default: false
        }
    }
}

public struct LibraryUnavailable: Hashable, Sendable {
    public var explanation: String
    public var waitingFile: String?

    public init(explanation: String, waitingFile: String? = nil) {
        self.explanation = explanation
        self.waitingFile = waitingFile
    }
}

struct LibraryUnavailableView<Actions: View>: View {
    let unavailable: LibraryUnavailable
    let actions: () -> Actions

    init(_ unavailable: LibraryUnavailable, @ViewBuilder actions: @escaping () -> Actions) {
        self.unavailable = unavailable
        self.actions = actions
    }

    var body: some View {
        ContentUnavailableView {
            Label(LibraryWords.notRunning, systemImage: "exclamationmark.triangle")
        } description: {
            Text(verbatim: unavailable.explanation)
            if let file = unavailable.waitingFile {
                Text(verbatim: LibraryWords.waitingFile(file))
                    .accessibilityIdentifier("library.waitingFile")
            }
        } actions: {
            actions()
        }
    }
}
