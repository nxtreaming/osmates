import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPlatform
import OSMatesPresentation
import SwiftUI

// Activity and Recordings take what LibraryNavigation asked of them once they show (ADR-0155).
struct LibraryActivity: View {
    @Environment(LibraryNavigation.self) private var navigation
    @Environment(ActivityModel.self) private var activity

    var body: some View {
        ActivityView(isInspectorShown: Bindable(navigation).isInspectorShown)
            .modifier(AgentsHost())
            #if DEBUG
                .modifier(TestActivityJournal.Probe(model: activity))
            #endif
            .onChange(of: navigation.requests[.activity], initial: true) {
                if case .machine(let machine) = navigation.take(.activity) {
                    activity.navigate(to: machine)
                }
            }
    }
}

struct LibraryRecordings: View {
    @Environment(LibraryNavigation.self) private var navigation
    @Environment(LibraryModel.self) private var library
    @Environment(RecordingsModel.self) private var recordings

    var body: some View {
        RecordingsView()
            .modifier(AgentsHost())
            .onChange(of: navigation.requests[.recordings], initial: true) {
                guard let request = navigation.take(.recordings) else { return }
                let name: String? =
                    if case .machine(let id?) = request { library.item(id)?.name } else { nil }
                recordings.take(request, machineName: name)
            }
    }
}

// What both ask the app for: osmatesd, the Mac's files, the library's navigation and Machine Settings.
private struct AgentsHost: ViewModifier {
    @Environment(LibraryNavigation.self) private var navigation
    @Environment(LibraryModel.self) private var library
    @Environment(WindowRequests.self) private var requests
    @Environment(\.openWindow) private var openWindow
    @Environment(\.daemon) private var daemon

    func body(content: Content) -> some View {
        content.environment(\.agentsHandlers, handlers)
    }

    private var handlers: AgentsHandlers {
        var handlers = AgentsHandlers(
            recording: recording, screenImage: { PNGScreen.image(from: $0, width: $1, height: $2) },
            showRecording: { navigation.showRecording($0, step: $1) },
            machines: library.items.filter { $0.isInLibrary && !$0.isCreation && !$0.isTemporary }.map {
                (id: $0.id, name: $0.name)
            },
            openSettings: { id in
                requests.requestPane(.agents, of: id)
                openWindow(id: MachineSettingsWindow.id, value: id)
            })
        #if DEBUG
            handlers.tableShowed = { TestActivityJournal.shared?.tableShowed($0, listing: $1) }
        #endif
        return handlers
    }

    private func recording(_ id: RecordingID) -> RecordingModel? {
        guard let daemon else { return nil }
        let files = HostFiles()
        return RecordingModel(
            id: id, recordings: daemon.recordings, audit: daemon.audit, reader: RecordingFileReader(files: files),
            files: files, quickLookFolder: RecordingView.quickLookFolder)
    }
}
