import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// One machine's settings in the Settings window's split view: its panes in the sidebar, the search over what this
// machine shows, Back and Forward, and its name as the title with the pane under it (ADR-0219).
public struct MachineSettingsView: View {
    let model: MachineSettingsModel?
    let navigation: MachineSettingsNavigation?
    let host: MachineSettingsHost

    public init(model: MachineSettingsModel?, navigation: MachineSettingsNavigation?, host: MachineSettingsHost) {
        self.model = model
        self.navigation = navigation
        self.host = host
    }

    public var body: some View {
        if let model, let navigation, model.isLoaded {
            MachineSettingsPanes(model: model, host: host)
                .environment(navigation)
        } else {
            placeholder
                .settingsWindowFrame()
        }
    }

    @ViewBuilder private var placeholder: some View {
        if let problem = model?.connectionProblem {
            ContentUnavailableView {
                Label {
                    Text("OSMates Isn’t Running", bundle: .module)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
            } description: {
                Text(verbatim: Explanation(problem).description)
            }
            .accessibilityIdentifier("settings.unavailable")
        } else {
            ProgressView {
                Text("Loading Settings", bundle: .module)
            }
        }
    }
}

// What the window takes from the Mac it runs on.
public struct MachineSettingsHost {
    // In points: the whole screen, and what a window can have of it; and whether it shows EDR, which
    // `NSScreen.maximumPotentialExtendedDynamicRangeColorComponentValue` above 1 says.
    public struct Screen: Hashable, Sendable {
        public var width: Int
        public var height: Int
        public var visibleWidth: Int
        public var visibleHeight: Int
        public var showsExtendedRange: Bool

        public init(width: Int, height: Int, visibleWidth: Int, visibleHeight: Int, showsExtendedRange: Bool = false) {
            self.width = width
            self.height = height
            self.visibleWidth = visibleWidth
            self.visibleHeight = visibleHeight
            self.showsExtendedRange = showsExtendedRange
        }
    }

    public var screen: Screen?
    // The library at a destination filtered to the machine, in front (ADR-0155).
    public var showInLibrary: @MainActor (SidebarItem, VirtualMachineID) -> Void
    // The grant editor with the machine fixed, which the app presents over the window (ADR-0107 point 6).
    public var allowAgent: @MainActor (VirtualMachineID) -> Void

    public init(
        screen: Screen?, showInLibrary: @escaping @MainActor (SidebarItem, VirtualMachineID) -> Void = { _, _ in },
        allowAgent: @escaping @MainActor (VirtualMachineID) -> Void = { _ in }
    ) {
        self.screen = screen
        self.showInLibrary = showInLibrary
        self.allowAgent = allowAgent
    }
}

private struct MachineSettingsPanes: View {
    let model: MachineSettingsModel
    @Environment(MachineSettingsNavigation.self) private var navigation
    let host: MachineSettingsHost

    var body: some View {
        let panes = MachineSettingsPane.allCases.filter { $0.isShown(by: model) }
        SettingsSplitView(
            panes: panes, search: MachineSettingsItem.search(of: model, screen: host.screen),
            identifier: "machineSettings", title: MachineSettingsWords.title(of: model.name),
            subtitle: navigation.pane.title
        ) { pane in
            VStack(spacing: 0) {
                if let problem = model.connectionProblem {
                    UnreachableNotice(problem: problem)
                    Divider()
                }
                MachineSettingsPaneView(pane: pane, model: model, host: host)
                    .disabled(!model.isReachable)
            }
        }
        .onChange(of: panes, initial: true) { navigation.keepShown(by: model) }
        .onChange(of: navigation.pane) { navigation.keepShown(by: model) }
        .alert(
            Text("The setting did not change.", bundle: .module),
            isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } })
        ) {
            Button(role: .cancel) {
            } label: {
                Text("OK", bundle: .module)
            }
            .keyboardShortcut(.defaultAction)
        } message: {
            Text(verbatim: model.failure.map { Explanation($0).description } ?? "")
        }
    }
}

// One pane's form, as the window and the index test draw it.
struct MachineSettingsPaneView: View {
    let pane: MachineSettingsPane
    let model: MachineSettingsModel
    let host: MachineSettingsHost

    var body: some View {
        switch pane {
        case .hardware: HardwarePane(model: model)
        case .storage: StoragePane(model: model)
        case .display: DisplayPane(model: model, screen: host.screen)
        case .sound: SoundPane(model: model)
        case .power: PowerPane(model: model)
        case .network: NetworkPane(model: model)
        case .sharing: SharingPane(model: model)
        case .devices: DevicesPane(model: model)
        case .usb: USBPane(model: model.usb, machine: model.name)
        case .snapshots: SnapshotPolicyPane(model: model)
        case .agents: AgentsPane(model: model, host: host)
        }
    }
}

private struct UnreachableNotice: View {
    let problem: any Error

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(
                    "OSMates isn’t running, so these settings are the last it gave, and they can’t change until it answers again.",
                    bundle: .module)
                Text(verbatim: Explanation(problem).description)
            }
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.unreachable")
    }
}

// A change osmatesd refused, under the control it is about (ADR-0104).
public struct SettingProblem: View {
    let error: (any Error)?

    public init(_ error: (any Error)?) {
        self.error = error
    }

    public var body: some View {
        if let error {
            ExplanationView(Explanation(error))
        }
    }
}
