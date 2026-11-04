import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The code is typed here, never shown: the person reads it on the other Mac (ADR-0151 point 4).
struct PairingSheet: View {
    @Environment(PairingModel.self) private var pairing
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var isTyping = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Pair a Mac")
                .font(.headline)
            content
            HStack {
                Spacer()
                Button(isDone ? "Done" : "Cancel", role: isDone ? nil : .cancel) { dismiss() }
                    .keyboardShortcut(isDone ? .defaultAction : .cancelAction)
                    .accessibilityIdentifier("pairing.close")
            }
        }
        .padding(20)
        .frame(width: 440)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pairing.sheet")
    }

    private var isDone: Bool {
        switch pairing.host {
        case .paired?, .ended?: true
        default: false
        }
    }

    @ViewBuilder private var content: some View {
        switch pairing.host {
        case .opening?, nil:
            ProgressView()
        case .waiting(let until)?:
            VStack(alignment: .leading, spacing: 8) {
                Text("On the other Mac, choose File > Connect to Mac… and pick this Mac.")
                if let until {
                    Text("This Mac waits until \(until.formatted(date: .omitted, time: .shortened)).")
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("pairing.waiting")
        case .asking(let name, let fingerprint, let left, let wrong)?:
            VStack(alignment: .leading, spacing: 10) {
                Text("Type the code “\(name)” shows.")
                Text("Its key is \(fingerprint.short); the other Mac shows this Mac's beside the code.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Code", text: $code, prompt: Text("6 digits"))
                    .font(.title2.monospacedDigit())
                    .onSubmit(type)
                    .accessibilityIdentifier("pairing.code")
                if wrong {
                    Text("That isn't the code. \(left) tries left.")
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("pairing.wrong")
                }
                HStack {
                    Spacer()
                    Button("Pair", action: type)
                        .keyboardShortcut(.defaultAction)
                        .disabled(PairingCode.typed(code) == nil || isTyping)
                        .accessibilityIdentifier("pairing.submit")
                }
            }
        case .paired(let mac)?:
            Label("Paired with “\(mac.name)”. Confirm on it that this Mac said so.", systemImage: "checkmark.circle")
                .accessibilityIdentifier("pairing.paired")
        case .ended(let end)?:
            Label(end.reason, systemImage: "exclamationmark.triangle")
                .accessibilityIdentifier("pairing.ended")
        }
        if let failure = pairing.failure {
            Text(Explanation(failure).description)
                .foregroundStyle(.red)
        }
    }

    private func type() {
        guard PairingCode.typed(code) != nil else { return }
        isTyping = true
        let typed = code
        Task {
            await pairing.type(typed)
            code = ""
            isTyping = false
        }
    }
}
