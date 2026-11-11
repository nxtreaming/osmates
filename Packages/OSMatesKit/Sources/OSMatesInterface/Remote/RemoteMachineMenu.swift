import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Sign In and Send Keys join the machine window's groups here: this window has no I/O menu (ADR-0048, ADR-0174).
public struct RemoteMachineMenuItems: View {
    private let model: RemoteMachineModel

    public init(model: RemoteMachineModel) {
        self.model = model
    }

    public var body: some View {
        item(model.startAction, enabled: model.canStart) { await model.start() }
        item(.suspend, enabled: model.canSuspend) { await model.suspend() }
        item(.shutDown, enabled: model.canShutDown) { await model.shutDown() }
        Divider()
        item(.takeControl, enabled: model.canTakeControl) { await model.takeControl() }
        item(.resumeAgent, enabled: model.canResumeAgent) { await model.resumeAgent() }
        item(.endAgentSession, enabled: model.canEndAgentSession) { await model.endAgentSession() }
        item(.undoAgentSession, enabled: model.canUndoAgentSession) { await model.undoAgentSession() }
        if model.machine.system == .macOS || model.machine.system == .windows {
            Divider()
            Button(RemoteMachineWords.signIn) {
                Task { await model.signIn(assumingLocked: false) }
            }
            .help(RemoteMachineWords.signInHelp(mac: model.macName))
            .disabled(!model.canSignIn)
            .accessibilityIdentifier("remoteMachine.menu.signIn")
        }
        Divider()
        Menu(SendKeysWords.menu) {
            RemoteSendKeysItems(model: model)
        }
        .disabled(!model.canSendKeys)
        .accessibilityIdentifier("remoteMachine.menu.sendKeys")
    }

    private func item(_ action: MachineAction, enabled: Bool, perform: @escaping @MainActor () async -> Void)
        -> some View
    {
        Button(action.title) {
            Task { await perform() }
        }
        .keyboardShortcut(action.menuShortcut)
        .help(RemoteMachineWords.help(of: action, mac: model.macName))
        .disabled(!enabled)
        .accessibilityIdentifier("remoteMachine.menu.\(action.rawValue)")
    }
}

// Each entry goes as the view's key changes, which take the machine from a driving agent (ADR-0085).
public struct RemoteSendKeysItems: View {
    private let model: RemoteMachineModel

    public init(model: RemoteMachineModel) {
        self.model = model
    }

    public var body: some View {
        ForEach(Array(model.sendKeys.enumerated()), id: \.offset) { index, group in
            if index > 0 {
                Divider()
            }
            ForEach(group, id: \.self, content: item)
        }
        if !model.lackingKeys.isEmpty {
            Divider()
            Menu(SendKeysWords.lacking) {
                ForEach(model.lackingKeys, id: \.self, content: item)
            }
        }
    }

    @ViewBuilder private func item(_ keys: SendKeys) -> some View {
        let button = Button(SendKeysWords.title(keys)) { model.send(keys) }
        if let help = SendKeysWords.help(keys, system: model.machine.system) {
            button.help(help)
        } else {
            button
        }
    }
}
