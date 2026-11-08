import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A row's records as the trail has them, with its strings as the trail escaped them (ADR-0107 point 7).
struct RecordInspector: View {
    @Environment(ActivityModel.self) private var model
    @Environment(\.agentsHandlers) private var handlers
    let row: ActivityRow?
    @State private var recording: RecordingSummary?
    @State private var isOpening = false

    var body: some View {
        if let row {
            Form {
                Section {
                    ReadableRow(Text("Time", bundle: .module), value: ActivityWords.preciseTime(row.time))
                    if let seq = row.seq {
                        ReadableRow(Text("Record", bundle: .module), value: String(seq))
                    }
                    ReadableRow(Text("Line", bundle: .module), value: row.file + ":" + String(row.line))
                    if let outcome = row.outcome {
                        LabeledContent {
                            Label(outcome.title, systemImage: outcome.symbolName)
                                .foregroundStyle(.primary)
                        } label: {
                            Text("Outcome", bundle: .module)
                        }
                    }
                }
                if let actor = row.actor {
                    Section {
                        ReadableRow(Text("Who", bundle: .module), value: ActivityWords.from(actor))
                        if let session = actor.session {
                            ReadableRow(Text("Session", bundle: .module), value: session)
                        }
                        if let organization = actor.organization {
                            ReadableRow(Text("Organization", bundle: .module), value: organization)
                        }
                    } header: {
                        Text("From", bundle: .module)
                    }
                }
                if let machine = row.machine {
                    Section {
                        if let name = machine.name {
                            ReadableRow(Text("Name", bundle: .module), value: name)
                        }
                        if let id = machine.id {
                            ReadableRow(Text("Identifier", bundle: .module), value: id.description)
                        }
                    } header: {
                        Text("Machine", bundle: .module)
                    }
                }
                ForEach(Array(row.records.enumerated()), id: \.offset) { _, parsed in
                    RecordDetails(record: parsed.record, intact: parsed.intact)
                }
                Section {
                    if let session = row.actor?.session {
                        Button {
                            model.filter.session = session
                        } label: {
                            Text("Show This Session", bundle: .module)
                        }
                        .disabled(model.filter.session == session)
                        .accessibilityIdentifier("agents.activity.showSession")
                    }
                    if let recording {
                        Button {
                            open(recording, at: row)
                        } label: {
                            Text("Show in Recording", bundle: .module)
                        }
                        .disabled(isOpening)
                        .accessibilityIdentifier("agents.activity.showInRecording")
                    }
                    Button {
                        ActivityTable.copy(row)
                    } label: {
                        Text("Copy Records", bundle: .module)
                    }
                    .accessibilityIdentifier("agents.activity.copyRecords")
                }
            }
            .formStyle(.grouped)
            .textSelection(.enabled)
            .accessibilityIdentifier("agents.activity.inspector")
            .task(id: row.id) { recording = await model.recording(for: row) }
        } else {
            ContentUnavailableView {
                Label {
                    Text("No Record Selected", bundle: .module)
                } icon: {
                    Image(systemName: "list.bullet.rectangle")
                }
            }
        }
    }

    // At the step of the row's record, once the recording's steps say which one it is.
    private func open(_ recording: RecordingSummary, at row: ActivityRow) {
        isOpening = true
        Task {
            let step = await model.step(of: row, in: recording.id)
            isOpening = false
            handlers.showRecording(recording.id, step)
        }
    }
}

private struct RecordDetails: View {
    let record: AuditRecord
    let intact: Bool

    var body: some View {
        Section {
            if !intact {
                Label {
                    Text("This line’s hash does not match it: it was changed.", bundle: .module)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                }
            }
            if let tool = record.tool {
                ReadableRow(Text("Tool", bundle: .module), value: tool.name)
                ReadableRow(Text("JSON-RPC ID", bundle: .module), value: tool.call)
            }
            if let op = record.op {
                ReadableRow(Text("Operation", bundle: .module), value: op)
            }
            if let job = record.job {
                ReadableRow(Text("Job", bundle: .module), value: job.description)
            }
            ForEach(record.detail.keys.sorted(), id: \.self) { key in
                ReadableRow(Text(verbatim: key), value: record.detail[key].map(ActivityWords.value) ?? "")
            }
            if let outcome = record.outcome {
                ReadableRow(Text("Result", bundle: .module), value: outcome.result.title)
                if let error = outcome.error {
                    ReadableRow(Text("Error", bundle: .module), value: error)
                }
                if let operation = outcome.operation {
                    ReadableRow(Text("Asked For", bundle: .module), value: operation)
                }
                if let reason = outcome.reason {
                    ReadableRow(Text("Reason", bundle: .module), value: reason)
                }
                if let text = outcome.text {
                    ReadableRow(Text("Text", bundle: .module), value: text)
                }
            }
        } header: {
            Text(verbatim: ActivityWords.recordType(record.type))
        }
    }
}

extension ReadableRow where Value == Text {
    init(_ label: Text, value: String) {
        self.init(label) { Text(verbatim: value) }
    }
}
