import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Show Reports: what waits and what went, each report's JSON exactly as it goes, read-only (ADR-0126 point 12).
struct ReportsSheet: View {
    @Environment(ReportsModel.self) private var reports
    @Environment(\.dismiss) private var dismiss
    @State private var selection: UUID?

    private var selected: ReportsModel.Row? {
        (reports.waitingRows + reports.sentRows).first { $0.id == selection }
    }

    var body: some View {
        VStack(spacing: 0) {
            if reports.waitingRows.isEmpty && reports.sentRows.isEmpty {
                ContentUnavailableView(
                    "No Reports", systemImage: "doc.text",
                    description: Text("Reports appear here before and after OSMates sends them."))
            } else {
                HStack(spacing: 0) {
                    List(selection: $selection) {
                        rows("Waiting", reports.waitingRows)
                        rows("Sent", reports.sentRows)
                    }
                    .frame(width: 280)
                    .accessibilityLabel("Reports")
                    Divider()
                    if let selected {
                        ScrollView {
                            Text(selected.json)
                                .font(.body.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding()
                        }
                        .accessibilityIdentifier("reports.json")
                    } else {
                        ContentUnavailableView("No Report Selected", systemImage: "doc.text")
                    }
                }
            }
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("reports.done")
            }
            .padding(16)
        }
        .frame(width: 760, height: 480)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reports.sheet")
        .task { await reports.reload() }
    }

    @ViewBuilder
    private func rows(_ title: LocalizedStringKey, _ rows: [ReportsModel.Row]) -> some View {
        if !rows.isEmpty {
            Section(title) {
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        text(for: row.subject)
                        Text(row.date, format: .dateTime)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .tag(row.id)
                    .accessibilityIdentifier("reports.row")
                }
            }
        }
    }

    private func text(for subject: ReportsModel.Row.Subject) -> Text {
        switch subject {
        case .crash(let process):
            return Text("Crash in \(name(process))")
        case .hang(let process, let milliseconds):
            let seconds = (Double(milliseconds) / 1000).formatted(.number.precision(.fractionLength(1)))
            return process == .worker
                ? Text("A machine's window stopped responding for \(seconds) seconds")
                : Text("OSMates stopped responding for \(seconds) seconds")
        case .usage(let day):
            var style = Date.FormatStyle.dateTime.day().month(.wide).year()
            style.timeZone = .gmt
            return Text("Usage for \(day.formatted(style))")
        case .unreadable:
            return Text("Report")
        }
    }

    private func name(_ process: ReportProcess) -> String {
        switch process {
        case .app: "OSMates"
        case .daemon: "osmatesd"
        case .cli: "osmates"
        case .worker: "OSMatesWorker"
        case .virtualization: String(localized: "a machine's Virtualization service")
        }
    }
}
