import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A cloud client the person signed in for on the tailnet page, asking for this Mac: the name it gave, the host its codes
// go to, where its details came from, the profile it gets and the passkey that asked. Don't Allow takes Escape and
// nothing takes Return, so a habit never allows (ADR-0194).
public struct CloudConsentView: View {
    public static let idealSize = CGSize(width: 480, height: 420)
    public static let minimumSize = CGSize(width: 420, height: 320)

    private let consent: CloudConsent
    private let others: Int
    private let answer: @MainActor (Bool) async -> Void
    @State private var isAnswering = false

    public init(_ consent: CloudConsent, others: Int, answer: @escaping @MainActor (Bool) async -> Void) {
        self.consent = consent
        self.others = others
        self.answer = answer
    }

    public static func title(of consent: CloudConsent) -> String {
        String(localized: "Allow “\(consent.client.name)” to use OSMates?", bundle: .module)
    }

    public var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Text(verbatim: Self.title(of: consent))
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("cloudConsent.title")
                    ReadableRow(Text("Codes Go To", bundle: .module)) {
                        Text(verbatim: consent.client.redirectHost)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("cloudConsent.redirectHost")
                    }
                    if let host = consent.client.documentHost {
                        ReadableRow(Text("Details From", bundle: .module)) {
                            Text(verbatim: host)
                                .textSelection(.enabled)
                        }
                    }
                    ReadableRow(Text("Tools", bundle: .module)) {
                        Text(verbatim: consent.profile.title)
                    }
                    ReadableRow(Text("Asked With", bundle: .module)) {
                        Text(verbatim: consent.passkey)
                    }
                    if consent.client.localhostOnly {
                        Warning(
                            Text(
                                "It sends its codes only to a computer’s own address, which any program there can take. Allow it only if you started this on that computer.",
                                bundle: .module))
                    }
                } footer: {
                    Text(
                        "The name is what the client calls itself. Allow it only if you just added OSMates as a connector there and its codes go where you expect. It asks you again before it uses a machine.",
                        bundle: .module)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if others > 0 {
                    Text("^[\(others) more client](inflect: true) waiting", bundle: .module)
                        .accessibilityIdentifier("cloudConsent.waiting")
                }
                Spacer()
                Button(String(localized: "Don’t Allow", bundle: .module), role: .cancel) { send(false) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("cloudConsent.deny")
                Button(String(localized: "Allow", bundle: .module)) { send(true) }
                    .accessibilityIdentifier("cloudConsent.allow")
            }
            .padding()
            .disabled(isAnswering)
        }
        .frame(
            minWidth: Self.minimumSize.width, idealWidth: Self.idealSize.width, maxWidth: .infinity,
            minHeight: Self.minimumSize.height, idealHeight: Self.idealSize.height, maxHeight: .infinity
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cloudConsent.window")
    }

    private func send(_ allow: Bool) {
        isAnswering = true
        Task {
            await answer(allow)
            isAnswering = false
        }
    }
}
