import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Above the systems: the person's words and Draft, which fills the form for them to check. Absent while Apple's
// on-device model is unavailable, so the systems below are the whole step (ADR-0201).
struct SetupAssistantField: View {
    @Bindable var assistant: SetupAssistantModel
    let creator: MachineCreatorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Describe the Machine", bundle: .module)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            HStack(alignment: .firstTextBaseline) {
                TextField(
                    text: $assistant.words,
                    prompt: Text("A Windows machine to test my installer", bundle: .module), axis: .vertical
                ) {
                    Text("Description", bundle: .module)
                }
                .labelsHidden()
                .lineLimit(1...4)
                .disabled(assistant.isDrafting || creator.isCreating)
                .onSubmit(draft)
                .accessibilityIdentifier("creator.assistant.words")
                if assistant.isDrafting {
                    ProgressView {
                        Text("Drafting…", bundle: .module)
                    }
                    .controlSize(.small)
                    .labelsHidden()
                    Button {
                        assistant.stop()
                    } label: {
                        Text("Stop", bundle: .module)
                    }
                    .accessibilityIdentifier("creator.assistant.stop")
                } else {
                    Button(action: draft) {
                        Text("Draft", bundle: .module)
                    }
                    .disabled(!assistant.canDraft || creator.isCreating)
                    .accessibilityIdentifier("creator.assistant.draft")
                }
            }
            if assistant.isTooLong {
                ProblemLabel(
                    String(localized: "Use at most \(MachineDraft.maximumWordsLength) characters.", bundle: .module),
                    severity: .error)
            }
            if let failure = assistant.failure {
                ProblemLabel(SetupAssistantWords.failure(failure), severity: .error)
                    .accessibilityIdentifier("creator.assistant.failure")
            }
            Text(
                "Apple Intelligence drafts it on this Mac. You check the form, then click Create.",
                bundle: .module
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .padding()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("creator.assistant")
    }

    private func draft() {
        assistant.start(into: creator)
    }
}
