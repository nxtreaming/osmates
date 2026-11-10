import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Pair a Mac…: the code is typed here, never shown, as the person reads it on the other Mac (ADR-0151 point 4).
public struct PairingSheet: View {
    public static let minimumWidth: CGFloat = 380
    public static let idealWidth: CGFloat = 440

    @Environment(PairingModel.self) private var pairing
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var isTyping = false
    @FocusState private var codeFocused: Bool

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    content
                } header: {
                    Text("Pair a Mac", bundle: .module)
                }
                if let failure = pairing.failure {
                    Section {
                        ExplanationView(Explanation(failure))
                            .accessibilityIdentifier("pairing.failure")
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            buttons
                .padding()
        }
        .frame(minWidth: Self.minimumWidth, idealWidth: Self.idealWidth)
        .presentationSizing(.fitted)
        // Done is the default once it ended; Cancel answers Escape before.
        .onExitCommand(perform: isDone ? { dismiss() } : nil)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pairing.sheet")
    }

    @ViewBuilder private var content: some View {
        switch pairing.host {
        case .opening?, nil:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Opening the pairing window…", bundle: .module)
            }
            .accessibilityElement(children: .combine)
        case .waiting(let until)?:
            Text("On the other Mac, choose Connect to a Mac… in Settings > Remote and pick this Mac.", bundle: .module)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("pairing.waiting")
            if let until {
                Text(
                    "This Mac waits until \(until.formatted(date: .omitted, time: .shortened)).", bundle: .module)
            }
        case .asking(let name, let fingerprint, let left, let wrong)?:
            Text("Type the code “\(name)” shows.", bundle: .module)
            LabeledContent {
                Text(verbatim: fingerprint.short)
                    .font(.body.monospaced())
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
            } label: {
                Text("Its Key", bundle: .module)
                Text("The other Mac shows this Mac’s key beside the code.", bundle: .module)
                    .foregroundStyle(.primary)
            }
            TextField(text: $code, prompt: Text("6 digits", bundle: .module)) {
                Text("Code", bundle: .module)
            }
            .monospacedDigit()
            .focused($codeFocused)
            .onSubmit(type)
            .onAppear { codeFocused = true }
            .accessibilityIdentifier("pairing.code")
            if wrong {
                Label {
                    Text("That isn’t the code. ^[\(left) try](inflect: true) left.", bundle: .module)
                } icon: {
                    Image(systemName: "xmark.octagon.fill")
                        .symbolRenderingMode(.multicolor)
                        .accessibilityHidden(true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("pairing.wrong")
            }
        case .paired(let mac)?:
            Label {
                Text("Paired with “\(mac.name)”. Confirm on it that this Mac said so.", bundle: .module)
            } icon: {
                Image(systemName: "checkmark.circle")
            }
            .accessibilityIdentifier("pairing.paired")
        case .ended(let end)?:
            Warning(Text(verbatim: end.reason))
                .accessibilityIdentifier("pairing.ended")
        }
    }

    private var buttons: some View {
        HStack {
            if isTyping {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(Text("Checking the Code", bundle: .module))
            }
            Spacer()
            if isDone {
                Button {
                    dismiss()
                } label: {
                    Text("Done", bundle: .module)
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("pairing.close")
            } else {
                Button(role: .cancel) {
                    dismiss()
                } label: {
                    Text("Cancel", bundle: .module)
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("pairing.close")
                if case .asking? = pairing.host {
                    Button(action: type) {
                        Text("Pair", bundle: .module)
                    }
                    .disabled(PairingCode.typed(code) == nil || isTyping)
                    .accessibilityIdentifier("pairing.submit")
                }
            }
        }
    }

    private var isDone: Bool {
        switch pairing.host {
        case .paired?, .ended?: true
        default: false
        }
    }

    private func type() {
        guard PairingCode.typed(code) != nil, !isTyping else { return }
        isTyping = true
        let typed = code
        Task {
            await pairing.type(typed)
            code = ""
            isTyping = false
        }
    }
}
