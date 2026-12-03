import AppKit
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import OSMatesVideo
import SwiftUI

// The app gives the window the screen it is on, the library it sends the person to, and the grant editor (ADR-0079).
// Each window keeps its own navigation, which a link or another window's request moves (ADR-0219).
struct MachineSettingsWindow: View {
    static let id = "machine-settings"

    let machine: VirtualMachineID
    @Environment(\.daemon) private var daemon
    @Environment(WindowRequests.self) private var requests
    @Environment(LibraryNavigation.self) private var navigation
    @Environment(ServiceRegistration.self) private var registration
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openWindow) private var openWindow
    @State private var model: MachineSettingsModel?
    @State private var navigation: MachineSettingsNavigation?
    @State private var screen = WindowScreenView.dimensions(of: NSScreen.main)
    @State private var editing: EditorItem?

    var body: some View {
        MachineSettingsView(model: model, navigation: navigation, host: host)
            .background(WindowScreen(screen: $screen))
            .sheet(item: $editing) { item in
                if let agents = model?.agents {
                    GrantEditorSheet(model: agents, fixedTarget: true, editor: item.editor)
                }
            }
            .task(id: machine) {
                guard let daemon else { return }
                navigation = MachineSettingsNavigation(
                    machine: machine, requested: requests.takePane(of: machine), memory: MachineSettingsMemory())
                let model = MachineSettingsModel(
                    machine: machine, service: daemon.service, jobs: daemon.jobs, recordings: daemon.recordings,
                    access: daemon.access, credentials: daemon.credentials, registration: registration,
                    cameras: AVFoundationCameraList())
                self.model = model
                await model.run()
                if model.isGone {
                    // Also over a sheet or an alert: nothing of a deleted machine is left to save.
                    withTransaction(\.dismissBehavior, .destructive) {
                        dismissWindow(id: Self.id, value: machine)
                    }
                }
            }
            // Before the window made its navigation, the request waits for it.
            .onChange(of: requests.panes) {
                guard let navigation, let pane = requests.takePane(of: machine) else { return }
                navigation.select(pane, shownBy: model)
            }
            // Otherwise SwiftUI hands its links to the library window, which comes forward instead.
            .handlesExternalEvents(preferring: [link], allowing: [link])
            .onOpenURL { url in
                guard let link = AppLink(url), link.machine == machine, case .settings(let pane) = link.destination
                else {
                    return
                }
                if let pane {
                    requests.requestPane(pane, of: machine)
                }
                openWindow(id: Self.id, value: machine)
            }
    }

    private var link: String {
        AppLink(machine: machine, destination: .settings(pane: nil)).url.absoluteString
    }

    private var host: MachineSettingsHost {
        MachineSettingsHost(
            screen: screen,
            showInLibrary: { item, machine in
                navigation.show(item, machine: machine)
                openWindow(id: OSMatesApp.libraryWindow)
            },
            allowAgent: { machine in
                guard let agents = model?.agents else { return }
                editing = EditorItem(editor: agents.editor(target: .machine(machine)))
            })
    }
}

// The screen the view's window is on, again when the window moves to another or the screens change.
private struct WindowScreen: NSViewRepresentable {
    @Binding var screen: MachineSettingsHost.Screen?

    func makeNSView(context: Context) -> WindowScreenView {
        WindowScreenView()
    }

    func updateNSView(_ view: WindowScreenView, context: Context) {
        view.changed = { screen in
            if self.screen != screen {
                self.screen = screen
            }
        }
    }
}

private final class WindowScreenView: NSView {
    var changed: (MachineSettingsHost.Screen?) -> Void = { _ in }
    private var observers: [any NSObjectProtocol] = []

    static func dimensions(of screen: NSScreen?) -> MachineSettingsHost.Screen? {
        screen.map {
            MachineSettingsHost.Screen(
                width: Int($0.frame.width), height: Int($0.frame.height), visibleWidth: Int($0.visibleFrame.width),
                visibleHeight: Int($0.visibleFrame.height),
                showsExtendedRange: $0.maximumPotentialExtendedDynamicRangeColorComponentValue > 1)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        guard let window else { return }
        let center = NotificationCenter.default
        let changes: [(Notification.Name, AnyObject?)] = [
            (NSWindow.didChangeScreenNotification, window),
            (NSApplication.didChangeScreenParametersNotification, nil),
        ]
        for (name, object) in changes {
            observers.append(
                center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.report() }
                })
        }
        // SwiftUI moves the view while it updates, when the state may not change.
        Task { [weak self] in self?.report() }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    private func report() {
        guard let window else { return }
        changed(Self.dimensions(of: window.screen ?? NSScreen.main))
    }
}
