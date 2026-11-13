import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A per-machine window has no toolbar panes, which only the app's Settings scene builds, so the panes are a sidebar.
public struct MachineSettingsView: View {
    let model: MachineSettingsModel?
    let host: MachineSettingsHost

    public init(model: MachineSettingsModel?, host: MachineSettingsHost) {
        self.model = model
        self.host = host
    }

    public var body: some View {
        Group {
            if let model, model.isLoaded {
                MachineSettingsPanes(model: model, host: host)
            } else if let problem = model?.connectionProblem {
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
        .frame(minWidth: 640, minHeight: 440)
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
    @Bindable var model: MachineSettingsModel
    let host: MachineSettingsHost

    var body: some View {
        TabView(selection: $model.pane) {
            tab(.hardware) { HardwarePane(model: model) }
            tab(.storage) { StoragePane(model: model) }
            tab(.display) { DisplayPane(model: model, screen: host.screen) }
            if model.hasSound {
                tab(.sound) { SoundPane(model: model) }
            }
            tab(.power) { PowerPane(model: model) }
            tab(.network) { NetworkPane(model: model) }
            tab(.sharing) { SharingPane(model: model) }
            // A builder takes ten tabs at most.
            Group {
                if model.hasSecurityKey || model.hasCamera {
                    tab(.devices) { DevicesPane(model: model) }
                }
                tab(.usb) { USBPane(model: model.usb, machine: model.name) }
                tab(.snapshots) { SnapshotPolicyPane(model: model) }
                tab(.agents) { AgentsPane(model: model, host: host) }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .navigationTitle(MachineSettingsWords.title(of: model.name))
        .navigationSubtitle(MachineSettingsWords.pane(model.pane))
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

    private func tab<Content: View>(
        _ pane: MachineSettingsPane, @ViewBuilder content: @escaping () -> Content
    ) -> some TabContent<MachineSettingsPane> {
        Tab(MachineSettingsWords.pane(pane), systemImage: MachineSettingsWords.symbol(pane), value: pane) {
            VStack(spacing: 0) {
                if let problem = model.connectionProblem {
                    UnreachableNotice(problem: problem)
                    Divider()
                }
                content()
                    .disabled(!model.isReachable)
            }
        }
    }
}

// A plain Label: a height-fitted text above the pane's form leaves the sidebar's TabView blank.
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
