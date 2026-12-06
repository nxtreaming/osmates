import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesLanguageModel
import OSMatesPresentation
import SwiftUI

// The Welcome window's scene content with what only the app has: the site's links, New Machine and Collect
// Diagnostics as sheets on the window, Settings > Account, the question window and the library, which Done and the
// window's close open on the first machine (ADR-0236).
struct WelcomeWindow: View {
    @Environment(WelcomeWindowModel.self) private var model
    @Environment(LibraryModel.self) private var library
    @Environment(LibraryNavigation.self) private var navigation
    @Environment(SettingsNavigation.self) private var settings
    @Environment(AgentQuestions.self) private var questions
    @Environment(UpdateModel.self) private var update
    @Environment(SoftwareUpdater.self) private var updater
    @Environment(\.diagnostics) private var diagnostics
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var journey: WelcomeJourney?

    var body: some View {
        Group {
            // A window shown again keeps its views; each opening's journey gets pages and tasks of its own.
            if let journey {
                WelcomeWindowView(journey: journey, handlers: handlers)
                    .task { await journey.begin() }
                    .task { await journey.run() }
                    .id(ObjectIdentifier(journey))
            }
        }
        .toolbar(removing: .title)
        .windowMinimizeBehavior(.disabled)
        .windowResizeAnchor(.topLeading)
        .sheet(item: Bindable(model).sheet) { sheet in
            switch sheet {
            case .otherSystems(let file):
                WelcomeCreatorSheet(creator: nil, file: file)
            case .customize(let creator):
                WelcomeCreatorSheet(creator: creator, file: nil)
            case .diagnostics(let model):
                DiagnosticsSheet(model: model)
            }
        }
        .background(WindowCloseReader { closed() })
        .onAppear {
            journey = model.journeyForWindow()
        }
        // The library holds the update's sheet; the welcome waits behind it until the update relaunches the app.
        .onChange(of: update.isSheetShown, initial: true) { _, shown in
            if shown {
                openWindow(id: OSMatesApp.libraryWindow)
            }
        }
    }

    private var handlers: WelcomeHandlers {
        WelcomeHandlers(
            appIcon: NSApp.applicationIconImage, privacyPolicy: HelpCommands.privacyPolicy,
            termsOfService: HelpCommands.termsOfService, updatesItself: updater.isAvailable, isBeta: updater.isBeta,
            opened: { ChosenFiles.opened($0, as: $1) },
            otherSystems: { model.sheet = .otherSystems($0) },
            customize: { model.sheet = .customize($0) },
            collectDiagnostics: {
                if let diagnostics {
                    model.sheet = .diagnostics(diagnostics.model(machine: nil))
                }
            },
            manageMacs: { settings.showAccount(signingIn: false, with: openWindow) },
            showInLibrary: { name in
                openWindow(id: OSMatesApp.libraryWindow)
                select(name)
            },
            answer: { question in
                if questions.open(question.link) {
                    openWindow(id: AgentQuestionWindow.id)
                }
            },
            finished: { _ in dismissWindow(id: WelcomeWindowModel.windowID) })
    }

    private func closed() {
        model.windowClosed(
            openLibrary: { openWindow(id: OSMatesApp.libraryWindow) }, select: { exit in select(exit.selection) })
    }

    private func select(_ name: String?) {
        guard let name, let item = library.items.first(where: { $0.name == name }) else { return }
        navigation.show(machine: item.id)
    }
}

// New Machine on the welcome window, at its first step for Other Systems… or a dropped file, or at the form of the
// desktop chosen for Customize…; what it creates becomes the first machine.
private struct WelcomeCreatorSheet: View {
    let creator: MachineCreatorModel?
    let file: URL?
    @Environment(WelcomeWindowModel.self) private var model
    @Environment(LibraryModel.self) private var library
    @Environment(AccountModel.self) private var account
    @Environment(\.dismiss) private var dismiss
    @State private var made: MachineCreatorModel?
    @State private var assistant: SetupAssistantModel?

    var body: some View {
        Group {
            if let shown = creator ?? made {
                MachineCreatorView(
                    creator: shown, host: .app(for: shown), waitingFile: nil,
                    assistant: creator == nil ? assistant : nil
                ) { job in
                    if let journey = model.journey {
                        Task { await journey.machine.adopt(job, from: shown) }
                    } else {
                        Task { await library.handOff(job, from: shown) }
                    }
                    dismiss()
                } cancel: {
                    dismiss()
                } madeFromTemplate: { machine in
                    let starts = shown.startsWhenReady
                    Task { await library.madeFromTemplate(machine, starts: starts) }
                    dismiss()
                }
                .interactiveDismissDisabled(shown.isCreating)
            } else {
                ProgressView()
                    .accessibilityLabel(Text("Loading Systems"))
                    .frame(
                        minWidth: MachineCreatorView.minimumSize.width, idealWidth: MachineCreatorView.idealSize.width,
                        minHeight: MachineCreatorView.minimumSize.height,
                        idealHeight: MachineCreatorView.idealSize.height)
            }
        }
        .presentationSizing(.fitted)
        .task {
            guard creator == nil, made == nil,
                let new = library.makeCreator(
                    defaultUser: GuestUserName.suggested(from: NSUserName()), availableKeys: PublicKeys.available())
            else { return }
            made = new
            let account = account
            assistant = SetupAssistantModel(drafter: SystemLanguageModelDrafter()) { account.entitlement }
            await new.load()
            if let file {
                await new.open(ChosenFiles.opened(file))
            }
        }
        .onChange(of: library.nameIndex) { _, index in (creator ?? made)?.taken = index }
    }
}

// The window's own close, whatever closes it: the close button, Command-W or Done. A quit closes nothing here.
private struct WindowCloseReader: NSViewRepresentable {
    let closed: @MainActor () -> Void

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.closed = closed
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {
        view.closed = closed
    }

    final class ReaderView: NSView {
        var closed: (@MainActor () -> Void)?
        private var observer: (any NSObjectProtocol)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
            guard let window else { return }
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.closed?() }
            }
        }
    }
}
