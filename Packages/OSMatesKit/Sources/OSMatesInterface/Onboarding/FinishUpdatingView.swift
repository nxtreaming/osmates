import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Finish Updating OSMates: what the earlier osmatesd still runs, and what happens to each (ADR-0093 point 17).
public struct FinishUpdatingView: View {
    // The table scrolls in a smaller sheet (probe P5).
    public static var minimumSize: CGSize { CGSize(width: 520, height: 360) }
    public static var idealSize: CGSize { CGSize(width: 600, height: 440) }

    @Environment(UpdateModel.self) private var update

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Finish Updating OSMates", bundle: .module)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: UpdateWords.summary(installed: update.installedVersion, running: update.runningVersion))
                    .fixedSize(horizontal: false, vertical: true)
                if let failure = update.failure {
                    UpdateFailureLabel(failure)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            UpdateTable(editable: true)
            Divider()
            HStack {
                Spacer()
                Button {
                    update.later()
                } label: {
                    Text("Later", bundle: .module)
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("update.later")
                Button {
                    Task { await update.finish() }
                } label: {
                    Text("Finish Update", bundle: .module)
                }
                .keyboardShortcut(update.canFinish ? KeyboardShortcut.defaultAction : nil)
                .disabled(!update.canFinish)
                .accessibilityIdentifier("update.finish")
            }
            .padding()
        }
        .frame(
            minWidth: Self.minimumSize.width, idealWidth: Self.idealSize.width, maxWidth: .infinity,
            minHeight: Self.minimumSize.height, idealHeight: Self.idealSize.height, maxHeight: .infinity
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("update.sheet")
    }
}

// The machines, jobs and creations the earlier osmatesd runs, in the plan's order: the state in the shared words, and
// the choice of what happens to it, or its step once the update goes on.
struct UpdateTable: View {
    @Environment(UpdateModel.self) private var update
    let editable: Bool

    // Laid out narrower than its ideal widths the table scrolls sideways, so they fit the library's narrowest detail;
    // wider, What Happens takes what Name and State leave past their largest.
    var body: some View {
        Table(update.rows) {
            TableColumn(Text("Name", bundle: .module)) { row in
                Text(verbatim: row.name)
                    .accessibilityIdentifier("update.name.\(row.id)")
            }
            .width(min: 60, ideal: 90, max: 140)
            TableColumn(Text("State", bundle: .module)) { row in
                Text(verbatim: UpdateWords.state(of: row))
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("update.state.\(row.id)")
            }
            .width(min: 60, ideal: 80, max: 130)
            TableColumn(Text("What Happens", bundle: .module)) { row in
                WhatHappens(row: row, editable: editable)
            }
            .width(min: 120, ideal: 150)
        }
        .accessibilityLabel(Text("Machines and Jobs", bundle: .module))
        .accessibilityIdentifier("update.rows")
    }
}

// The pop-up of the row's choices while the person can still choose, the choice read only in the library's view, else
// its step, and why a choice is missing.
private struct WhatHappens: View {
    @Environment(UpdateModel.self) private var update
    let row: UpdateModel.Row
    let editable: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if editable, !row.choices.isEmpty, row.step == .holds || row.step == .failed {
                Picker(selection: choice) {
                    ForEach(row.choices, id: \.self) { choice in
                        Text(verbatim: UpdateWords.label(of: choice)).tag(choice)
                    }
                } label: {
                    Text("What happens to \(row.name)", bundle: .module)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("update.choice.\(row.id)")
            } else if let step = UpdateWords.progress(of: row.step) {
                Text(verbatim: step)
                    .accessibilityIdentifier("update.step.\(row.id)")
            } else if let choice = row.choice {
                Text(verbatim: UpdateWords.label(of: choice))
                    .accessibilityIdentifier("update.chosen.\(row.id)")
            }
            if let note = row.reason ?? row.why {
                Text(verbatim: note)
                    .font(.callout)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("update.note.\(row.id)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var choice: Binding<UpdateChoice> {
        Binding(
            get: { row.choice ?? row.choices.first ?? .wait },
            set: { update.choose($0, for: row.id) })
    }
}

// osmatesd's or the transition's words, after a warning symbol in the system's colors.
struct UpdateFailureLabel: View {
    let failure: String

    init(_ failure: String) {
        self.failure = failure
    }

    var body: some View {
        Label {
            Text(verbatim: failure)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
                .accessibilityHidden(true)
        }
        .accessibilityIdentifier("update.failure")
    }
}
