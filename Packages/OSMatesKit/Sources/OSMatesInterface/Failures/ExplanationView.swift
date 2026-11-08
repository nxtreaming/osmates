import OSMatesDomain
import SwiftUI

// A failure in place, under the field or in the form it concerns: its symbol, what went wrong, what to do, and up to two
// buttons that do it (ADR-0104). osmatesd's words show as it gives them, the guest's escaped (ADR-0102).
public struct ExplanationView: View {
    private let explanation: Explanation
    private let needsFile: Bool
    private let perform: ((RecoveryAction) -> Void)?

    // Without `perform`, the actions are left out: the surface offers them elsewhere.
    public init(
        _ explanation: Explanation, needsFile: Bool = false, perform: ((RecoveryAction) -> Void)? = nil
    ) {
        self.explanation = explanation
        self.needsFile = needsFile
        self.perform = perform
    }

    public var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: explanation.problem.description)
                    .fixedSize(horizontal: false, vertical: true)
                if let suggestion = explanation.suggestion, !suggestion.isEmpty {
                    // The secondary color measures below 4.5:1 in a grouped form (ADR-0047 point 16).
                    Text(verbatim: suggestion)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let perform, !explanation.actions.isEmpty {
                    ButtonRow {
                        ForEach(explanation.actions, id: \.self) { action in
                            Button(action.title(needsFile: needsFile)) { perform(action) }
                        }
                    }
                }
            }
        } icon: {
            Image(systemName: Self.symbolName(of: explanation.kind))
                .symbolRenderingMode(.multicolor)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
    }

    // A request that can work later warns; anything else failed.
    public nonisolated static func symbolName(of kind: ProblemKind) -> String {
        switch kind {
        case .temporary: "exclamationmark.triangle.fill"
        case .failed, .wrongInput: "xmark.octagon.fill"
        }
    }
}
