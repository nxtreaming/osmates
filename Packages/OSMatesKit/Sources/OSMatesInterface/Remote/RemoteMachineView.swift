import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A machine on a paired Mac: its display, which the app supplies, with the view's state over it and the toolbar's
// Take Control, Resume Agent and Sign In (ADR-0174).
public struct RemoteMachineView<Display: View>: View {
    @Bindable private var model: RemoteMachineModel
    private let display: Display
    private let openAgain: () -> Void

    public init(model: RemoteMachineModel, openAgain: @escaping () -> Void, @ViewBuilder display: () -> Display) {
        self.model = model
        self.openAgain = openAgain
        self.display = display()
    }

    public var body: some View {
        ZStack {
            if model.isOpen {
                display
                    .opacity(model.heldReason == nil ? 1 : 0.3)
                    .accessibilityHidden(model.heldReason != nil)
            }
            state
        }
        .frame(minWidth: 480, minHeight: 300)
        .navigationTitle(model.machine.name)
        .navigationSubtitle(RemoteMachineWords.subtitle(model))
        .toolbar { toolbar }
        .alert(
            model.actionFailure.map { RemoteMachineWords.failureTitle($0, machine: model.machine.name) } ?? "",
            isPresented: Binding(get: { model.actionFailure != nil }, set: { if !$0 { model.actionFailure = nil } })
        ) {
            Button(RemoteMachineWords.ok, role: .cancel) { model.actionFailure = nil }
                .keyboardShortcut(.defaultAction)
        } message: {
            if let failure = model.actionFailure {
                Text(verbatim: RemoteMachineWords.failureMessage(failure))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remoteMachine.window")
    }

    @ViewBuilder private var state: some View {
        switch model.phase {
        case .opening:
            ProgressView(RemoteMachineWords.connecting(to: model.macName))
                .accessibilityIdentifier("remoteMachine.opening")
        case .showing:
            EmptyView()
        case .held:
            if let explanation = model.heldExplanation {
                ContentUnavailableView {
                    Label {
                        Text(verbatim: explanation.problem.description)
                    } icon: {
                        Image(systemName: "pause.circle")
                    }
                } description: {
                    if let suggestion = explanation.suggestion {
                        Text(verbatim: suggestion)
                    }
                } actions: {
                    if model.heldOffersSignIn {
                        Button(RemoteMachineWords.signIn) {
                            Task { await model.signIn(assumingLocked: model.heldReason == .locked) }
                        }
                        .disabled(model.isSigningIn)
                    }
                }
                .accessibilityIdentifier("remoteMachine.held")
            }
        case .ended(let end):
            ContentUnavailableView {
                Label(
                    RemoteMachineWords.ended(end, machine: model.machine.name, mac: model.macName),
                    systemImage: "rectangle.slash")
            } description: {
                Text(RemoteMachineWords.whatToDo(after: end, mac: model.macName))
            } actions: {
                Button(RemoteMachineWords.openAgain, action: openAgain)
            }
            .accessibilityIdentifier("remoteMachine.ended")
        case .refused(let explanation):
            ContentUnavailableView {
                Label {
                    Text(verbatim: explanation.problem.description)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
            } description: {
                if let suggestion = explanation.suggestion {
                    Text(verbatim: suggestion)
                }
            } actions: {
                Button(RemoteMachineWords.openAgain, action: openAgain)
            }
            .accessibilityIdentifier("remoteMachine.refused")
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if model.canResumeAgent {
                Button {
                    Task { await model.resumeAgent() }
                } label: {
                    Label(MachineAction.resumeAgent.title, systemImage: MachineAction.resumeAgent.symbolName)
                }
                .help(MachineAction.resumeAgent.help)
                .accessibilityIdentifier("remoteMachine.resumeAgent")
            } else {
                Button {
                    Task { await model.takeControl() }
                } label: {
                    Label(MachineAction.takeControl.title, systemImage: MachineAction.takeControl.symbolName)
                }
                .help(MachineAction.takeControl.help)
                .disabled(!model.canTakeControl)
                .accessibilityIdentifier("remoteMachine.takeControl")
            }
            if model.machine.system == .macOS || model.machine.system == .windows {
                Button {
                    Task { await model.signIn(assumingLocked: false) }
                } label: {
                    Label(RemoteMachineWords.signIn, systemImage: "person.badge.key")
                }
                .help(RemoteMachineWords.signInHelp(mac: model.macName))
                .disabled(!model.canSignIn)
                .accessibilityIdentifier("remoteMachine.signIn")
            }
        }
    }
}

public enum RemoteMachineWords {
    public static var signIn: String { String(localized: "Sign In", bundle: .module) }
    public static var openAgain: String { String(localized: "Open Again", bundle: .module) }
    public static var ok: String { String(localized: "OK", bundle: .module) }
    public static var notListed: String { String(localized: "This Machine Isn’t Listed", bundle: .module) }
    public static var notListedDescription: String {
        String(
            localized: "The paired Mac doesn’t list it now. Open it again from Remote Macs in the library.",
            bundle: .module)
    }

    // The window has no I/O menu, so while VoiceOver keeps Control-Option, leaving the window releases the keyboard.
    public static func displayHelp(releasesWithChord: Bool) -> String {
        releasesWithChord
            ? String(
                localized:
                    "Click the display to send keys to the machine. Press Control-Option to release the keyboard. While an agent uses the machine, click, scroll or type in it to take control.",
                bundle: .module)
            : String(
                localized:
                    "Click the display to send keys to the machine. Switch to another window to release the keyboard. While an agent uses the machine, click, scroll or type in it to take control.",
                bundle: .module)
    }

    public static func signInHelp(mac: String) -> String {
        String(localized: "Type the password “\(mac)” keeps for this machine", bundle: .module)
    }

    public static func connecting(to mac: String) -> String {
        String(localized: "Connecting to “\(mac)”…", bundle: .module)
    }

    // Who drives the machine, else the Mac it runs on.
    @MainActor
    public static func subtitle(_ model: RemoteMachineModel) -> String {
        guard let lease = model.lease else { return String(localized: "On “\(model.macName)”", bundle: .module) }
        return lease.isPaused
            ? String(localized: "You have control. “\(lease.name)” is paused.", bundle: .module)
            : String(localized: "\(lease.holder) is using this machine.", bundle: .module)
    }

    public static func ended(_ end: RemoteViewEnd, machine: String, mac: String) -> String {
        switch end {
        case .closed: String(localized: "The View of “\(machine)” Ended", bundle: .module)
        case .machineStopped: String(localized: "“\(machine)” Stopped", bundle: .module)
        case .inputOverflow, .inputStalled: String(localized: "Input Didn’t Reach “\(machine)”", bundle: .module)
        case .malformed: String(localized: "The View of “\(machine)” Broke Off", bundle: .module)
        case .notAllowed: String(localized: "“\(mac)” No Longer Lets This Mac In", bundle: .module)
        }
    }

    public static func whatToDo(after end: RemoteViewEnd, mac: String) -> String {
        switch end {
        case .closed:
            String(
                localized: "“\(mac)” closed the connection. Open the view again once it can be reached.",
                bundle: .module)
        case .machineStopped:
            String(localized: "Start it on “\(mac)”, then open the view again.", bundle: .module)
        case .inputOverflow:
            String(localized: "More input came than “\(mac)” takes at once. Open the view again.", bundle: .module)
        case .inputStalled:
            String(
                localized:
                    "Input waited more than 10 seconds for “\(mac)”, so the view ended rather than let it land late. Check the network between the two Macs, then open the view again.",
                bundle: .module)
        case .malformed:
            String(
                localized:
                    "A message didn’t fit the view. Open the view again; if it happens again, update OSMates on both Macs.",
                bundle: .module)
        case .notAllowed:
            String(localized: "Pair the two Macs again in Settings > Remote.", bundle: .module)
        }
    }

    public static func failureTitle(_ failure: RemoteMachineModel.ActionFailure, machine: String) -> String {
        switch failure {
        case .signInFailed, .refused(.signIn, _): String(localized: "“\(machine)” was not signed in", bundle: .module)
        case .refused(.takeControl, _): String(localized: "Control was not taken", bundle: .module)
        case .refused(.resumeAgent, _): String(localized: "The agent was not resumed", bundle: .module)
        }
    }

    // osmatesd's words as it gives them, or the system's refusal of the password.
    public static func failureMessage(_ failure: RemoteMachineModel.ActionFailure) -> String {
        switch failure {
        case .signInFailed:
            String(
                localized: "The machine didn’t take the password. Sign in at the machine’s window on its own Mac.",
                bundle: .module)
        case .refused(_, let text): text
        }
    }
}
