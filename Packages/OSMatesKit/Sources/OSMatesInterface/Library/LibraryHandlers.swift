import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The app performs each action with its confirmations, panels and windows (ADR-0155).
public struct LibraryHandlers {
    public var actions: @MainActor (LibraryEntry) -> MachineActions
    // An action the engine allows that the app cannot offer now, as Open in VS Code without VS Code.
    public var offers: @MainActor (MachineAction, LibraryEntry) -> Bool
    public var perform: @MainActor (MachineAction, LibraryEntry) -> Void
    // Return and a double-click on a row.
    public var primary: @MainActor (LibraryEntry) -> Void
    public var newMachine: @MainActor () -> Void
    // The empty library's Get Started…, which opens the Welcome window at the first machine (ADR-0236).
    public var getStarted: @MainActor () -> Void
    public var open: @MainActor () -> Void
    // A running machine of a paired Mac, in a window of its own (ADR-0174).
    public var openRemote: @MainActor (RemoteDeviceID, RemoteMachine) -> Void
    // While osmatesd does not answer, no machine's action is offered.
    public var isAvailable: Bool
    // The row whose name the sidebar edits in place, the new name it sends, and the end of an edit or of a refusal's
    // alert (ADR-0235).
    public var renaming: LibraryRenaming?
    public var rename: @MainActor (LibraryEntry, String) -> Void
    public var cancelRename: @MainActor () -> Void
    public var dismissRenameRefusal: @MainActor () -> Void

    public init(
        actions: @escaping @MainActor (LibraryEntry) -> MachineActions = { $0.actions },
        offers: @escaping @MainActor (MachineAction, LibraryEntry) -> Bool = { _, _ in true },
        perform: @escaping @MainActor (MachineAction, LibraryEntry) -> Void = { _, _ in },
        primary: @escaping @MainActor (LibraryEntry) -> Void = { _ in },
        newMachine: @escaping @MainActor () -> Void = {}, getStarted: @escaping @MainActor () -> Void = {},
        open: @escaping @MainActor () -> Void = {},
        openRemote: @escaping @MainActor (RemoteDeviceID, RemoteMachine) -> Void = { _, _ in },
        isAvailable: Bool = true, renaming: LibraryRenaming? = nil,
        rename: @escaping @MainActor (LibraryEntry, String) -> Void = { _, _ in },
        cancelRename: @escaping @MainActor () -> Void = {},
        dismissRenameRefusal: @escaping @MainActor () -> Void = {}
    ) {
        self.actions = actions
        self.offers = offers
        self.perform = perform
        self.primary = primary
        self.newMachine = newMachine
        self.getStarted = getStarted
        self.open = open
        self.openRemote = openRemote
        self.isAvailable = isAvailable
        self.renaming = renaming
        self.rename = rename
        self.cancelRename = cancelRename
        self.dismissRenameRefusal = dismissRenameRefusal
    }

    // While osmatesd does not answer, a context menu has no actions; a menu and the toolbar show theirs disabled.
    @MainActor
    public func items(of entry: LibraryEntry, in placement: ActionPlacement) -> [[MachineActions.Item]] {
        guard isAvailable || placement == .machineMenu || placement == .libraryToolbar else { return [] }
        return actions(entry).items(in: placement)
            .map { group in group.filter { offers($0.action, entry) } }
            .filter { !$0.isEmpty }
    }
}

extension EnvironmentValues {
    @Entry public var libraryHandlers = LibraryHandlers()
}

// The machine whose row's name is a field, and why the name last sent was refused (ADR-0235).
public struct LibraryRenaming: Hashable, Sendable {
    public var machine: VirtualMachineID
    public var refusal: MachineNameRefusal?

    public init(machine: VirtualMachineID, refusal: MachineNameRefusal? = nil) {
        self.machine = machine
        self.refusal = refusal
    }
}

// ⌘⌫ deletes the machine from the sidebar or Overview, nothing from Snapshots, whose Delete takes a snapshot.
public enum LibraryFocusArea: Hashable, Sendable {
    case sidebar, overview, snapshots
}

// SwiftUI gives `.searchable` no Find command.
public struct FindAction {
    private let focus: @MainActor () -> Void

    public init(_ focus: @escaping @MainActor () -> Void) {
        self.focus = focus
    }

    @MainActor
    public func callAsFunction() {
        focus()
    }
}

extension FocusedValues {
    @Entry public var libraryFocusArea: LibraryFocusArea?
    @Entry public var find: FindAction?
    // What View > Show Sidebar toggles, from each window whose sidebar hides: not SidebarCommands, which would also
    // hide the sidebar Settings always shows (ADR-0218).
    @Entry public var sidebarVisibility: Binding<NavigationSplitViewVisibility>?
}

extension MachineAction {
    // The library's Machine menu keeps the shortcuts the app had: ⌘R, ⌥⌘R, ⇧⌘R, ⌥⌘, and ⌘⌫. A machine has one of
    // Start's two alternates, which share ⌥⌘R.
    public var menuShortcut: KeyboardShortcut? {
        switch self {
        case .start, .resume: KeyboardShortcut("r")
        case .startWithBasicDisplay, .startInRecovery: KeyboardShortcut("r", modifiers: [.command, .option])
        case .shutDown: KeyboardShortcut("r", modifiers: [.command, .shift])
        case .openSettings: KeyboardShortcut(",", modifiers: [.command, .option])
        case .delete: KeyboardShortcut(.delete)
        default: nil
        }
    }

    public var symbolName: String {
        switch self {
        case .start, .resume, .resumeCreation: "play.fill"
        case .startWithBasicDisplay: "play"
        case .startInRecovery: "lifepreserver"
        case .pause: "pause.fill"
        case .suspend: "moon.zzz"
        case .shutDown: "power"
        case .forceStop: "bolt.slash"
        case .restart: "arrow.clockwise"
        case .cancelStart: "xmark.circle"
        case .showWindow: "macwindow"
        case .openTerminal: "apple.terminal"
        case .openVSCode: "chevron.left.forwardslash.chevron.right"
        case .takeControl: "hand.raised"
        case .resumeAgent: "cursorarrow.rays"
        case .endAgentSession: "stop.circle"
        case .undoAgentSession: "arrow.uturn.backward"
        case .takeSnapshot: "camera"
        case .showSnapshots: "clock.arrow.circlepath"
        case .updateMacOS: "arrow.down.circle"
        case .openSettings: "gearshape"
        case .isolate: "lock.shield"
        case .insertDisc: "opticaldisc"
        case .ejectDisc: "eject"
        case .compactDisk: "arrow.down.right.and.arrow.up.left"
        case .exportDisk: "square.and.arrow.up"
        case .moveToVolume: "externaldrive"
        case .showInFinder: "folder"
        case .rename: "pencil"
        case .stopCreating: "xmark.circle"
        case .delete: "trash"
        case .showActivity: "list.bullet.rectangle"
        case .showRecordings: "record.circle"
        case .showInLibrary: "sidebar.left"
        case .askAgent: "bubble.left.and.text.bubble.right"
        case .makeTemplate: "square.stack"
        case .removeTemplate: "arrow.uturn.backward.circle"
        case .newFromTemplate: "plus.square.on.square"
        }
    }
}

// Without a selected machine, the Machine menu shows each slot's first action disabled.
public struct MachineActionItems: View {
    @Environment(\.libraryHandlers) private var handlers
    @FocusedValue(\.libraryFocusArea) private var focusArea
    private let entry: LibraryEntry?
    private let placement: ActionPlacement

    public init(_ entry: LibraryEntry?, in placement: ActionPlacement) {
        self.entry = entry
        self.placement = placement
    }

    public var body: some View {
        let groups = entry.map { handlers.items(of: $0, in: placement) } ?? Self.unselected(placement)
        ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
            if index > 0 {
                Divider()
            }
            ForEach(group) { item in
                button(item)
            }
        }
    }

    // Each place's first action, off.
    private static func unselected(_ placement: ActionPlacement) -> [[MachineActions.Item]] {
        let none = MachineActions(MachineCondition(phase: .stopped, origin: nil))
        return placement.groups.map { group in
            group.map { slot in
                let action: MachineAction =
                    switch slot.choice {
                    case .action(let action): action
                    case .startOrResume, .primary: .start
                    case .lifecycle: .shutDown
                    case .window: .showWindow
                    case .control: .takeControl
                    case .template: .makeTemplate
                    }
                var item = none.item(action)
                item.refusal = .origin(nil)
                return item
            }
        }
    }

    @ViewBuilder private func button(_ item: MachineActions.Item) -> some View {
        let menu = placement == .machineMenu
        let base = Button(LibraryWords.title(of: item.action, hasDisc: entry?.disc != nil)) {
            if let entry { handlers.perform(item.action, entry) }
        }
        .keyboardShortcut(menu ? item.action.menuShortcut : nil)
        .disabled(!item.isEnabled || !handlers.isAvailable || (menu && item.action == .delete && !deletesByKey))
        .accessibilityIdentifier("machine.\(item.action.rawValue)")
        if let alternate = item.alternates.first {
            base.modifierKeyAlternate(.option) {
                Button(alternate.action.title) {
                    if let entry { handlers.perform(alternate.action, entry) }
                }
                .keyboardShortcut(menu ? alternate.action.menuShortcut : nil)
                .disabled(!alternate.isEnabled || !handlers.isAvailable)
                .accessibilityIdentifier("machine.\(alternate.action.rawValue)")
            }
        } else {
            base
        }
    }

    private var deletesByKey: Bool {
        focusArea == .sidebar || focusArea == .overview
    }
}
