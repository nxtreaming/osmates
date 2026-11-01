import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Kept copies stay the command line's: reading Time Machine's needs Full Disk Access (ADR-0107 point 9).
struct VerifyTrailSheet: View {
    @Environment(ActivityModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Verify the Audit Trail")
                .font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    result
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            .frame(minHeight: 200)
            Text(
                "To check a copy of the trail kept elsewhere, such as in Time Machine, run `osmates audit verify --against <folder>` in Terminal."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560, height: 440)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agents.verify")
        .task {
            await model.verify()
        }
        .onDisappear {
            model.verification = nil
        }
    }

    @ViewBuilder private var result: some View {
        switch model.verification {
        case .checking, nil:
            HStack {
                ProgressView()
                    .controlSize(.small)
                Text("Checking every record of the trail…")
            }
        case .failed(let error):
            Label(Explanation(error).description, systemImage: "exclamationmark.triangle")
        case .done(let verification):
            if verification.problems.isEmpty {
                Label("No Problem Found", systemImage: "checkmark.shield")
                    .font(.title3)
                    .accessibilityIdentifier("agents.verify.noProblem")
            }
            Text(summary(verification))
            ForEach(Array(verification.problems.enumerated()), id: \.offset) { _, problem in
                Label(problem.description, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
            ForEach(Array(verification.gaps.enumerated()), id: \.offset) { _, gap in
                Text("\(gap.count) records could not be written from \(gap.from) to \(gap.to): \(gap.reason).")
            }
            ForEach(Array(verification.prunes.enumerated()), id: \.offset) { _, prune in
                Text("Retention removed records \(prune.first) to \(prune.last) (\(prune.file)) at \(prune.time).")
                    .foregroundStyle(.secondary)
            }
            ForEach(verification.notes, id: \.self) { note in
                Text(note)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func summary(_ verification: AuditVerification) -> String {
        let records =
            verification.first.map { first in
                String(localized: "records \(first) to \(verification.last ?? first)")
            } ?? String(localized: "no records")
        return String(
            localized:
                "Checked \(verification.files) files, \(records). \(verification.headsMatched) of \(verification.headsChecked) heads matched."
        )
    }
}
