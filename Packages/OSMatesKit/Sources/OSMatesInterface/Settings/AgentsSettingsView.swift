import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The clients `osmates mcp install` knows, those on this Mac first, each with Connect… or Change… (ADR-0107 point 2,
// ADR-0155).
public struct AgentsSettingsView: View {
    @Environment(AgentAppsModel.self) private var model

    public init() {}

    public var body: some View {
        Form {
            if !model.canRegister {
                Section {
                    Warning(
                        Text(
                            "OSMates runs from a disk image. Move it to the Applications folder to connect apps: an app’s settings would name a copy that goes when the image is ejected.",
                            bundle: .module)
                    )
                    .accessibilityIdentifier("agents.apps.readOnly")
                }
                .settingsItem(member: .agentApps)
            }
            Section {
                rows(model.apps(.yes))
                if model.apps(.yes).isEmpty {
                    Text("OSMates found none of these apps on this Mac.", bundle: .module)
                        .foregroundStyle(.primary)
                }
            } header: {
                Text("On This Mac", bundle: .module)
            }
            .settingsItem(.agentApps)
            if !model.apps(.unknown).isEmpty {
                Section {
                    rows(model.apps(.unknown))
                } header: {
                    Text("Settings Can’t Be Read", bundle: .module)
                } footer: {
                    Text(
                        "OSMates can’t tell whether these apps are on this Mac until it can read their settings.",
                        bundle: .module
                    )
                    .foregroundStyle(.primary)
                }
                .settingsItem(member: .agentApps)
            }
            if !model.apps(.no).isEmpty {
                Section {
                    rows(model.apps(.no))
                } header: {
                    Text("Not Found", bundle: .module)
                }
                .settingsItem(member: .agentApps)
            }
        }
        .formStyle(.grouped)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agents.apps")
        .task { await model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refresh() }
        }
        .sheet(item: Binding(get: { model.sheet }, set: { if $0 == nil { model.cancel() } })) { _ in
            ConnectSheet()
        }
        .onChange(of: model.done?.id) {
            if let done = model.done {
                AccessibilityNotification.Announcement(AgentAppWords.done(done)).post()
            }
        }
    }

    private func rows(_ apps: [AgentApp]) -> some View {
        ForEach(apps) { app in
            AppRow(app: app)
        }
    }
}

private struct AppRow: View {
    @Environment(AgentAppsModel.self) private var model
    let app: AgentApp

    var body: some View {
        LabeledContent {
            Button {
                Task { await app.isConnected ? model.change(app) : model.connect(app) }
            } label: {
                Text(app.isConnected ? "Change…" : "Connect…", bundle: .module)
            }
            .disabled(!model.canConnect)
            .accessibilityLabel(Text(verbatim: AgentAppWords.connect(app)))
            .accessibilityIdentifier("agents.apps.\(app.id).connect")
        } label: {
            Text(verbatim: app.name)
            Text(verbatim: AgentAppWords.detail(of: app))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("agents.apps.\(app.id).state")
        }
        .contextMenu {
            Button {
                Task { await model.disconnect(app) }
            } label: {
                Text("Disconnect…", bundle: .module)
            }
            .disabled(!app.isConnected || !model.canConnect)
            Button {
                if let file = existingFile {
                    NSWorkspace.shared.activateFileViewerSelecting([file])
                }
            } label: {
                Text("Show in Finder", bundle: .module)
            }
            .disabled(existingFile == nil)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agents.apps.\(app.id)")
    }

    private var existingFile: URL? {
        app.files.map(\.url).first { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
    }
}
