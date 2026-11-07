import AppKit
import OSMatesPresentation
import SwiftUI

// The clients `osmates mcp install` knows, those on this Mac first, each with Connect… or Change… (ADR-0107 point 2).
struct AppsView: View {
    @Environment(AgentAppsModel.self) private var model
    @Environment(LibraryNavigation.self) private var navigation
    // Settings > Agents has no search field, so the library's query must not hide its apps.
    var followsLibrarySearch = true

    var body: some View {
        let search = followsLibrarySearch ? navigation.destinationSearch : ""
        let shown = model.apps(matching: search)
        Group {
            if shown.isEmpty, !model.apps.isEmpty {
                ContentUnavailableView.search(text: search)
            } else {
                List {
                    if !model.canRegister {
                        Label(
                            "OSMates runs from a disk image. Move it to the Applications folder to connect apps: an app’s settings would name a copy that goes when the image is ejected.",
                            systemImage: "exclamationmark.triangle"
                        )
                    }
                    Section("On This Mac") {
                        ForEach(shown.filter(\.isOnMac)) { app in
                            AppRow(app: app)
                        }
                    }
                    Section("Not Found") {
                        ForEach(shown.filter { !$0.isOnMac }) { app in
                            AppRow(app: app)
                        }
                    }
                }
                .accessibilityLabel("Apps")
                .accessibilityIdentifier("agents.apps")
            }
        }
        .task { await model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refresh() }
        }
        .sheet(item: Binding(get: { model.sheet }, set: { if $0 == nil { model.cancel() } })) { _ in
            ConnectSheet()
        }
        .onChange(of: model.result?.app.id) { _, id in
            if id != nil, let result = model.result {
                AccessibilityNotification.Announcement(AgentText.done(result.action, app: result.app)).post()
            }
        }
    }
}

private struct AppRow: View {
    @Environment(AgentAppsModel.self) private var model
    let app: AgentApp

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name)
                Text(AgentText.state(app.state))
                    .font(.caption)
                if case .unreadable(let reason) = app.state {
                    Text(reason)
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer()
            Button(app.isConnected ? "Change…" : "Connect…") {
                Task { await app.isConnected ? model.change(app) : model.connect(app) }
            }
            .disabled(!model.canConnect)
            .accessibilityIdentifier("agents.apps.\(app.id).connect")
        }
        .contextMenu {
            Button("Disconnect…") { Task { await model.disconnect(app) } }
                .disabled(!app.isConnected || !model.canConnect)
            Button("Show in Finder") { showInFinder() }
                .disabled(existingFile == nil)
        }
    }

    private var existingFile: URL? {
        app.files.first { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
    }

    private func showInFinder() {
        if let file = existingFile {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        }
    }
}
