import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A row's records as the trail has them, with its strings as the trail escaped them (ADR-0107 point 7).
struct RecordInspector: View {
    @Environment(ActivityModel.self) private var model
    @Environment(RecordingsModel.self) private var recordings
    @AppStorage(AgentsWindow.sectionKey) private var section = AgentsSection.apps
    let row: ActivityRow?
    @State private var recording: RecordingSummary?

    var body: some View {
        if let row {
            Form {
                Section {
                    LabeledContent("Time", value: ActivityText.preciseTime(row.time))
                    if let seq = row.seq {
                        LabeledContent("Record", value: String(seq))
                    }
                    LabeledContent("Line", value: row.file + ":" + String(row.line))
                    LabeledContent("Outcome", value: ActivityText.outcome(row.outcome))
                }
                if let actor = row.actor {
                    Section("From") {
                        LabeledContent("Who", value: ActivityText.from(actor))
                        if let session = actor.session {
                            LabeledContent("Session", value: session)
                        }
                        if let organization = actor.organization {
                            LabeledContent("Organization", value: organization)
                        }
                    }
                }
                if let machine = row.machine {
                    Section("Machine") {
                        if let name = machine.name {
                            LabeledContent("Name", value: name)
                        }
                        if let id = machine.id {
                            LabeledContent("Identifier", value: id.description)
                        }
                    }
                }
                ForEach(Array(row.records.enumerated()), id: \.offset) { _, parsed in
                    RecordDetails(record: parsed.record, intact: parsed.intact)
                }
                Section {
                    if let session = row.actor?.session {
                        Button("Show This Session") { model.filter.session = session }
                    }
                    if let recording {
                        Button("Show in Recording") {
                            recordings.opened = recording.id
                            section = .recordings
                        }
                    }
                    Button("Copy Records") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(row.lines.joined(separator: "\n") + "\n", forType: .string)
                    }
                }
            }
            .formStyle(.grouped)
            .textSelection(.enabled)
            .accessibilityIdentifier("agents.activity.inspector")
            .task(id: row.id) { recording = await model.recording(for: row) }
        } else {
            ContentUnavailableView("No Record Selected", systemImage: "list.bullet.rectangle")
        }
    }
}

private struct RecordDetails: View {
    let record: AuditRecord
    let intact: Bool

    var body: some View {
        Section(record.type.rawValue) {
            if !intact {
                Label("This line’s hash does not match it: it was changed.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
            if let tool = record.tool {
                LabeledContent("Tool", value: tool.name)
                LabeledContent("JSON-RPC ID", value: tool.call)
            }
            if let op = record.op {
                LabeledContent("Operation", value: op)
            }
            if let job = record.job {
                LabeledContent("Job", value: job.description)
            }
            ForEach(record.detail.keys.sorted(), id: \.self) { key in
                LabeledContent(key, value: record.detail[key].map(ActivityText.value) ?? "")
            }
            if let outcome = record.outcome {
                LabeledContent("Result", value: outcome.result.rawValue)
                if let error = outcome.error {
                    LabeledContent("Error", value: error)
                }
                if let operation = outcome.operation {
                    LabeledContent("Asked For", value: operation)
                }
                if let reason = outcome.reason {
                    LabeledContent("Reason", value: reason)
                }
                if let text = outcome.text {
                    LabeledContent("Text", value: text)
                }
            }
        }
    }
}
