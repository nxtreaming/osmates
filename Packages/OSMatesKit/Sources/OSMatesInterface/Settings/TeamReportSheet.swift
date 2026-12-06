import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Show Report: the report to the team as the bytes that go, sorted keys and all (ADR-0239 point 4).
struct TeamReportSheet: View {
    static let minimumWidth: CGFloat = 480
    static let idealWidth: CGFloat = 600
    static let minimumHeight: CGFloat = 320

    @Environment(AccountModel.self) private var account
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            content
            Divider()
            HStack {
                Button {
                    copy()
                } label: {
                    Text("Copy", bundle: .module)
                }
                .disabled(text == nil)
                .accessibilityIdentifier("settings.account.teamReport.copy")
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Text("Done", bundle: .module)
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("settings.account.teamReport.done")
            }
            .padding()
        }
        .frame(minWidth: Self.minimumWidth, idealWidth: Self.idealWidth, minHeight: Self.minimumHeight)
        .presentationSizing(.fitted)
        .onExitCommand { dismiss() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.account.teamReportSheet")
    }

    private var text: String? {
        guard let report = account.team?.report, let data = try? report.encoded() else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    @ViewBuilder private var content: some View {
        if let view = account.team, let text {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: TeamReportWords.reportTitle(view))
                    .font(.title)
                Text(verbatim: TeamReportWords.reportKind(view))
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings.account.teamReport.kind")
                GroupBox {
                    ScrollView {
                        Text(verbatim: text)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                            .accessibilityIdentifier("settings.account.teamReport.text")
                    }
                }
            }
            .scenePadding()
        } else {
            ContentUnavailableView {
                Label {
                    Text("No Report", bundle: .module)
                } icon: {
                    Image(systemName: "doc.text")
                }
            } description: {
                Text("osmatesd couldn’t make the report to your team now.", bundle: .module)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func copy() {
        guard let text else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
