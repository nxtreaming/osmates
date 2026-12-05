import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The app performs each button with its registration, the library and its windows (ADR-0232).
public struct BackgroundServiceHandlers {
    public var perform: @MainActor (BackgroundServiceAction) -> Void
    // A registration runs, and Turn On and Try Again wait for it.
    public var isRegistering: Bool

    public init(
        perform: @escaping @MainActor (BackgroundServiceAction) -> Void = { _ in }, isRegistering: Bool = false
    ) {
        self.perform = perform
        self.isRegistering = isRegistering
    }
}

extension EnvironmentValues {
    @Entry public var backgroundService = BackgroundServiceHandlers()
}

// In place of what needs the background service: the state's title and what to do, `note` under it, and the state's
// buttons as an empty state's, extra large with the next step prominent.
public struct BackgroundServiceUnavailableView<Actions: View>: View {
    private let state: BackgroundServiceState
    private let note: String?
    private let actions: Actions

    public init(_ state: BackgroundServiceState, note: String? = nil, @ViewBuilder actions: () -> Actions) {
        self.state = state
        self.note = note
        self.actions = actions()
    }

    public var body: some View {
        ContentUnavailableView {
            Label(BackgroundServiceWords.title(state), systemImage: BackgroundServiceWords.symbolName(state))
        } description: {
            Text(verbatim: BackgroundServiceWords.description(state))
            if let note {
                Text(verbatim: note)
                    .accessibilityIdentifier("service.note")
            }
        } actions: {
            actions
                .controlSize(.extraLarge)
        }
        .accessibilityIdentifier("service.unavailable")
    }
}

extension BackgroundServiceUnavailableView where Actions == BackgroundServiceButtons {
    public init(_ state: BackgroundServiceState, note: String? = nil) {
        self.init(state, note: note) { BackgroundServiceButtons(state, style: .glass) }
    }
}

// The state's buttons, the next step last: glass in an empty state, the system's push buttons in a form.
public struct BackgroundServiceButtons: View {
    public enum Style: Sendable {
        case form, glass
    }

    @Environment(\.backgroundService) private var service
    private let actions: [BackgroundServiceAction]
    private let style: Style

    public init(_ state: BackgroundServiceState, style: Style = .form) {
        actions = state.actions
        self.style = style
    }

    public var body: some View {
        ForEach(actions, id: \.self) { action in
            styled(
                Button(BackgroundServiceWords.title(of: action)) { service.perform(action) }
                    .disabled(action.registers && service.isRegistering)
                    .accessibilityIdentifier("service.\(action.rawValue)"),
                isNext: action == actions.last)
        }
    }

    @ViewBuilder private func styled(_ button: some View, isNext: Bool) -> some View {
        switch (style, isNext) {
        case (.form, _): button
        case (.glass, true): button.buttonStyle(.glassProminent)
        case (.glass, false): button.buttonStyle(.glass)
        }
    }
}

// A form's line for a state that needs the person: its symbol and what to do. Settings > General names the state in
// its Status row above it.
public struct BackgroundServiceExplanation: View {
    private let state: BackgroundServiceState

    public init(_ state: BackgroundServiceState) {
        self.state = state
    }

    public var body: some View {
        Label {
            Text(verbatim: BackgroundServiceWords.description(state))
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbolName)
                .symbolRenderingMode(isFailure ? .multicolor : .monochrome)
                .accessibilityHidden(true)
        }
        .accessibilityIdentifier("service.problem")
    }

    // Turned off is the person's choice, not a failure, and takes no color.
    private var isFailure: Bool {
        switch state {
        case .running, .off: false
        case .waitingForApproval, .didNotStart, .missingFromApp, .notResponding: true
        }
    }

    private var symbolName: String {
        switch state {
        case .running, .off: "info.circle"
        case .waitingForApproval: "exclamationmark.triangle.fill"
        case .didNotStart, .missingFromApp, .notResponding: "xmark.octagon.fill"
        }
    }
}
