import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A per-machine window has no toolbar panes, which only the app's Settings scene builds, so the panes are a sidebar.
public struct MachineSettingsView<OtherPane: View>: View {
    let model: MachineSettingsModel?
    let host: MachineSettingsHost
    let otherPane: (MachineSettingsPane, MachineSettingsModel) -> OtherPane

    public init(
        model: MachineSettingsModel?, host: MachineSettingsHost,
        @ViewBuilder otherPane: @escaping (MachineSettingsPane, MachineSettingsModel) -> OtherPane
    ) {
        self.model = model
        self.host = host
        self.otherPane = otherPane
    }

    public var body: some View {
        Group {
            if let model, model.isLoaded {
                MachineSettingsPanes(model: model, host: host, otherPane: otherPane)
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
    // In points: the whole screen, and what a window can have of it.
    public struct Screen: Hashable, Sendable {
        public var width: Int
        public var height: Int
        public var visibleWidth: Int
        public var visibleHeight: Int

        public init(width: Int, height: Int, visibleWidth: Int, visibleHeight: Int) {
            self.width = width
            self.height = height
            self.visibleWidth = visibleWidth
            self.visibleHeight = visibleHeight
        }
    }

    public var screen: Screen?

    public init(screen: Screen?) {
        self.screen = screen
    }
}

private struct MachineSettingsPanes<OtherPane: View>: View {
    @Bindable var model: MachineSettingsModel
    let host: MachineSettingsHost
    let otherPane: (MachineSettingsPane, MachineSettingsModel) -> OtherPane

    var body: some View {
        TabView(selection: $model.pane) {
            tab(.hardware) { HardwarePane(model: model) }
            tab(.storage) { StoragePane(model: model) }
            tab(.display) { DisplayPane(model: model, screen: host.screen) }
            if model.hasSound {
                tab(.sound) { SoundPane(model: model) }
            }
            tab(.power) { PowerPane(model: model) }
            tab(.network) { otherPane(.network, model) }
            tab(.sharing) { otherPane(.sharing, model) }
            tab(.snapshots) { otherPane(.snapshots, model) }
            tab(.agents) { otherPane(.agents, model) }
        }
        .tabViewStyle(.sidebarAdaptable)
        .navigationTitle(MachineSettingsWords.title(of: model.name))
        .navigationSubtitle(MachineSettingsWords.pane(model.pane))
        .alert(
            Text("The setting did not change.", bundle: .module),
            isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } })
        ) {
            Button {
            } label: {
                Text("OK", bundle: .module)
            }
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
