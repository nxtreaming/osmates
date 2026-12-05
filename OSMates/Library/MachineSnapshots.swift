import AppKit
import OSMatesDomain
import OSMatesInterface
import OSMatesPlatform
import OSMatesPresentation
import SwiftUI

// The model waits without an alert while osmatesd does not answer; the app asks first and opens windows (ADR-0155).
struct MachineSnapshots: View {
    // Resolved: HostFiles writes only along a path without a link, and /var is one.
    static let quickLookFolder: URL = {
        let temporary = URL.temporaryDirectory.path(percentEncoded: false)
        let resolved = (try? HostFiles().resolve(temporary).path) ?? temporary
        return URL(filePath: resolved, directoryHint: .isDirectory)
            .appending(path: Bundle.main.bundleIdentifier ?? "com.osmates.OSMates", directoryHint: .isDirectory)
            .appending(path: "Snapshot Screens", directoryHint: .isDirectory)
    }()

    let machine: VirtualMachineID
    @Environment(\.daemon) private var daemon
    @Environment(WindowRequests.self) private var requests
    @Environment(LibraryNavigation.self) private var navigation
    @Environment(\.openWindow) private var openWindow
    @State private var model: SnapshotsModel?
    @State private var showsTakeSheet = false

    var body: some View {
        Group {
            if let model, model.isLoaded, model.machine == machine {
                SnapshotsView(
                    model: model, showsTakeSheet: $showsTakeSheet,
                    isInspectorShown: Bindable(navigation).isInspectorShown, host: host
                )
                .onChange(of: requests.snapshotSheets, initial: true) { takeRequest() }
            } else if let problem = model?.connectionProblem {
                // The model reads again by itself, so the state has no button (ADR-0232).
                BackgroundServiceUnavailableView(.notResponding(Explanation(problem))) {}
            } else {
                ProgressView()
                    .accessibilityLabel(Text("Loading Snapshots"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: machine) {
            guard let daemon else { return }
            let model = SnapshotsModel(
                machine: machine, service: daemon.service, jobs: daemon.jobs, files: HostFiles(),
                quickLookFolder: Self.quickLookFolder)
            self.model = model
            await model.run()
            model.closeQuickLook()
        }
    }

    // The Machine menu asked for the sheet, maybe before the view showed.
    private func takeRequest() {
        guard model?.isLoaded == true, requests.takeSnapshotSheet(of: machine) else { return }
        showsTakeSheet = true
    }

    private var host: SnapshotsHost {
        SnapshotsHost(
            ask: { question in
                let style: Confirmation.Style =
                    switch question.button {
                    case .byDefault: .ordinary
                    case .withoutDefault: .withoutDefault
                    case .destructive: .destructive
                    }
                return await Confirmation.ask(
                    question.words.title, detail: question.words.message, action: question.words.action, style: style)
            },
            showAutomaticSnapshots: { [machine, requests, openWindow] in
                requests.requestPane(.snapshots, of: machine)
                openWindow(id: MachineSettingsWindow.id, value: machine)
            })
    }
}
