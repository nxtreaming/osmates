import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The app gives the views it keeps, its destinations and the update's pending view (ADR-0155), and performs the
// background service's buttons through `BackgroundServiceHandlers` (ADR-0232).
public struct LibraryShell<Destination: View, UpdatePending: View>: View {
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

    public init(
        selection: Binding<SidebarItem?>, machineView: Binding<LibraryNavigation.MachineView>,
        isInspectorShown: Binding<Bool> = .constant(true),
        columns: Binding<NavigationSplitViewVisibility> = .constant(.automatic),
        sections: LibrarySections, detail: LibraryDetail, search: Binding<String>, unavailable: LibraryUnavailable,
        @ViewBuilder destination: @escaping (LibraryDetail) -> Destination,
        @ViewBuilder updatePending: @escaping () -> UpdatePending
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
        // Rename… edits the name where it is, so a hidden sidebar shows (ADR-0235).
        .onChange(of: handlers.renaming?.machine) { _, machine in
            if machine != nil, columns == .detailOnly {
                columns = .all
            }
        }
    }

    @ViewBuilder private var detailView: some View {
        switch detail {
        case .updatePending:
            updatePending()
        case .unavailable:
            BackgroundServiceUnavailableView(
                unavailable.state, note: unavailable.waitingFile.map(LibraryWords.waitingFile))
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
                Button(LibraryWords.getStarted) { handlers.getStarted() }
                    .buttonStyle(.glassProminent)
                    .accessibilityIdentifier("library.getStarted")
                Button(LibraryWords.newMachine) { handlers.newMachine() }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("library.emptyNewMachine")
            }
            .controlSize(.extraLarge)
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
        UpdateToolbarItem()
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

// Why the library can't show machines, and the file that opens in the creator once it can (ADR-0122).
public struct LibraryUnavailable: Hashable, Sendable {
    public var state: BackgroundServiceState
    public var waitingFile: String?

    public init(_ state: BackgroundServiceState, waitingFile: String? = nil) {
        self.state = state
        self.waitingFile = waitingFile
    }
}
