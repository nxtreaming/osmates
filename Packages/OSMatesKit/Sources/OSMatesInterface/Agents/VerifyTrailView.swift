import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Activity's Verify Trail…: osmatesd checks every record of the trail, the chain between them and the heads it logged,
// and names the file and line of each problem. A copy kept elsewhere stays the command line's: reading Time Machine's
// needs Full Disk Access (ADR-0098 point 11).
public struct VerifyTrailView: View {
    public static let idealSize = CGSize(width: 560, height: 480)
    public static let minimumSize = CGSize(width: 440, height: 320)

    private let model: ActivityModel
    private let done: @MainActor () -> Void

    public init(model: ActivityModel, done: @escaping @MainActor () -> Void) {
        self.model = model
        self.done = done
    }

    public var body: some View {
        VStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Spacer()
                Button {
                    done()
                } label: {
                    Text("Done", bundle: .module)
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("agents.verify.done")
            }
            .padding()
        }
        .frame(
            minWidth: Self.minimumSize.width, idealWidth: Self.idealSize.width, maxWidth: .infinity,
            minHeight: Self.minimumSize.height, idealHeight: Self.idealSize.height, maxHeight: .infinity
        )
        .onExitCommand(perform: done)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agents.verify")
        .task { await model.verify() }
        .onDisappear { model.endVerification() }
    }

    @ViewBuilder private var content: some View {
        switch model.verification {
        case .checking?, nil:
            ProgressView {
                Text("Checking every record of the trail…", bundle: .module)
            }
            .accessibilityIdentifier("agents.verify.checking")
        case .failed(let error)?:
            ContentUnavailableView {
                Label {
                    Text("The Trail Can’t Be Checked", bundle: .module)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
            } description: {
                Text(verbatim: Explanation(error).description)
            } actions: {
                Button {
                    Task { await model.verify() }
                } label: {
                    Text("Try Again", bundle: .module)
                }
                .accessibilityIdentifier("agents.verify.tryAgain")
            }
        case .done(let verification)?:
            VerificationForm(verification: verification)
        }
    }
}

private struct VerificationForm: View {
    let verification: AuditVerification

    var body: some View {
        Form {
            Section {
                if verification.problems.isEmpty {
                    Label {
                        Text("No Problem Found", bundle: .module)
                    } icon: {
                        Image(systemName: "checkmark.shield")
                    }
                    .accessibilityIdentifier("agents.verify.noProblem")
                } else {
                    Label {
                        Text(verbatim: ActivityWords.problemsFound(verification.problems.count))
                    } icon: {
                        Image(systemName: "xmark.octagon.fill")
                            .symbolRenderingMode(.multicolor)
                    }
                    .accessibilityIdentifier("agents.verify.problemsFound")
                }
                ReadableRow(Text("Files", bundle: .module), value: verification.files.formatted())
                ReadableRow(Text("Records", bundle: .module), value: ActivityWords.checkedRecords(verification))
                if let span = ActivityWords.checkedSpan(verification) {
                    ReadableRow(Text("Span", bundle: .module), value: span)
                }
                ReadableRow(Text("Heads Matched", bundle: .module), value: ActivityWords.matchedHeads(verification))
            } footer: {
                Text(
                    "The command line can also check a copy of the trail kept elsewhere, such as in Time Machine.",
                    bundle: .module
                )
                .foregroundStyle(.primary)
            }
            if !verification.problems.isEmpty {
                Section {
                    ForEach(Array(verification.problems.enumerated()), id: \.offset) { _, problem in
                        Label {
                            Text(verbatim: problem.description)
                                .textSelection(.enabled)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .symbolRenderingMode(.multicolor)
                        }
                    }
                } header: {
                    Text("Problems", bundle: .module)
                }
            }
            if !verification.gaps.isEmpty {
                Section {
                    ForEach(Array(verification.gaps.enumerated()), id: \.offset) { _, gap in
                        Text(verbatim: ActivityWords.gap(gap))
                    }
                } header: {
                    Text("Records Not Written", bundle: .module)
                }
            }
            if !verification.prunes.isEmpty {
                Section {
                    ForEach(Array(verification.prunes.enumerated()), id: \.offset) { _, prune in
                        Text(verbatim: ActivityWords.prune(prune))
                    }
                } header: {
                    Text("Removed by Retention", bundle: .module)
                }
            }
            if !verification.notes.isEmpty {
                Section {
                    ForEach(verification.notes, id: \.self) { note in
                        Text(verbatim: note)
                    }
                } header: {
                    Text("Notes", bundle: .module)
                }
            }
        }
        .formStyle(.grouped)
        .textSelection(.enabled)
        .accessibilityIdentifier("agents.verify.result")
    }
}
