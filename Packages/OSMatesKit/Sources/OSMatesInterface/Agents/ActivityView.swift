import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The audit trail, newest first, in a table with filters, the window's search and a live tail (ADR-0107 point 7).
public struct ActivityView: View {
    @Environment(ActivityModel.self) private var model
    @Binding private var isInspectorShown: Bool
    @State private var isWindowVisible = false
    @State private var selection: ActivityRow.ID?
    @State private var isVerifying = false

    public init(isInspectorShown: Binding<Bool>) {
        _isInspectorShown = isInspectorShown
    }

    public var body: some View {
        content
            .toolbar { ActivityToolbar(isVerifying: $isVerifying) }
            .sheet(isPresented: $isVerifying) {
                VerifyTrailView(model: model) { isVerifying = false }
                    .presentationSizing(.fitted)
            }
            .inspector(isPresented: $isInspectorShown) {
                RecordInspector(row: model.listing[selection])
                    .inspectorColumnWidth(min: 240, ideal: 300, max: 420)
            }
            .background(WindowVisibility(isVisible: $isWindowVisible))
            .task(id: model.filter.range) { await model.load() }
            // The Machine picker's machines, apart from the range and the pages.
            .task { await model.readMachines() }
            // The tail runs while the section shows and some of its window is on screen, also with another app in
            // front.
            .task(id: isWindowVisible) {
                if isWindowVisible {
                    await model.tail()
                }
            }
            .task(id: model.filter) { await model.fill() }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) {
                _ in model.dayChanged()
            }
    }

    @ViewBuilder private var content: some View {
        @Bindable var model = model
        if let problem = model.problem, !model.isLoaded {
            ActivityProblem(problem: problem) { await model.load() }
        } else {
            VStack(spacing: 0) {
                ActivityTable(
                    listing: model.listing, selection: $selection, sort: $model.sort,
                    rowShown: { index in Task { await model.rowShown(at: index) } },
                    showSession: { model.filter.session = $0 }, showMachine: { model.show($0) }
                )
                .overlay { empty }
                if !model.rows.isEmpty {
                    note
                }
                if let problem = model.machinesProblem {
                    ActivityMachinesProblem(problem: problem) { await model.readMachines() }
                }
            }
        }
    }

    // Nothing to show: an error or the cap say why, then an empty range, then filters that keep no row.
    @ViewBuilder private var empty: some View {
        if model.rows.isEmpty, model.listing.generation == model.newestListing {
            if let problem = model.problem {
                ActivityProblem(problem: problem) { await model.load() }
            } else if model.isCapped {
                ContentUnavailableView {
                    Label {
                        Text("No Results", bundle: .module)
                    } icon: {
                        Image(systemName: "magnifyingglass")
                    }
                } description: {
                    Text(verbatim: ActivityWords.capped)
                }
            } else if model.isLoading {
                EmptyView()
            } else if model.loadedRows == 0 {
                ContentUnavailableView {
                    Label(ActivityWords.noActivity, systemImage: "list.bullet.rectangle")
                } description: {
                    Text(verbatim: ActivityWords.noActivityDescription(model.filter.range))
                }
                .accessibilityIdentifier("agents.activity.empty")
            } else if model.filter.search.isEmpty {
                ContentUnavailableView.search
                    .accessibilityIdentifier("agents.activity.noResults")
            } else {
                ContentUnavailableView.search(text: model.filter.search)
                    .accessibilityIdentifier("agents.activity.noResults")
            }
        }
    }

    // Under the rows that show: why the rest may be missing.
    @ViewBuilder private var note: some View {
        if let problem = model.problem {
            Label {
                Text(verbatim: Explanation(problem).description)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
            }
            .modifier(ActivityNote())
            .accessibilityIdentifier("agents.activity.problem")
        } else if model.isCapped {
            Label(ActivityWords.capped, systemImage: "info.circle")
                .modifier(ActivityNote())
        }
    }
}

private struct ActivityNote: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.callout)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// The picker lists the library's machines alone until osmatesd lists the trail's.
private struct ActivityMachinesProblem: View {
    let problem: any Error
    let retry: () async -> Void

    var body: some View {
        let text = String(
            localized: "The Machine menu lists only the library’s machines. \(Explanation(problem).description)",
            bundle: .module)
        HStack {
            Label {
                Text(verbatim: text)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
            }
            .help(text)
            Spacer()
            Button {
                Task { await retry() }
            } label: {
                Text("Try Again", bundle: .module)
            }
            .controlSize(.small)
        }
        .modifier(ActivityNote())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agents.activity.machinesProblem")
    }
}

// The trail could not be read: osmatesd's explanation and Try Again (ADR-0104).
private struct ActivityProblem: View {
    let problem: any Error
    let retry: () async -> Void

    var body: some View {
        let explanation = Explanation(problem)
        ContentUnavailableView {
            Label {
                Text("Activity Can’t Be Read", bundle: .module)
            } icon: {
                Image(systemName: ExplanationView.symbolName(of: explanation.kind))
                    .symbolRenderingMode(.multicolor)
            }
        } description: {
            Text(verbatim: explanation.problem.description)
            if let suggestion = explanation.suggestion {
                Text(verbatim: suggestion)
            }
        } actions: {
            Button {
                Task { await retry() }
            } label: {
                Text("Try Again", bundle: .module)
            }
        }
        .accessibilityIdentifier("agents.activity.problem")
    }
}

// Range, Machine, From, Problems Only and, while one session shows, All Sessions; the search is the window's. Verify
// Trail… checks the whole trail, whatever shows.
struct ActivityToolbar: ToolbarContent {
    @Environment(ActivityModel.self) private var model
    @Binding var isVerifying: Bool

    var body: some ToolbarContent {
        ToolbarItem(placement: .status) {
            if model.isLoading {
                ActivityReading()
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            ActivityRangePicker()
            ActivityMachinePicker()
            ActivityFromPicker()
            ActivityProblemsToggle()
            if model.filter.session != nil {
                ActivityAllSessionsButton()
            }
            Button {
                isVerifying = true
            } label: {
                Label {
                    Text("Verify Trail…", bundle: .module)
                } icon: {
                    Image(systemName: "checkmark.shield")
                }
            }
            .help(String(localized: "Check that no record of the trail was changed or removed", bundle: .module))
            .accessibilityIdentifier("agents.activity.verify")
        }
    }
}

struct ActivityReading: View {
    @Environment(ActivityModel.self) private var model

    var body: some View {
        ProgressView {
            Text(verbatim: ActivityWords.reading(model.records))
        }
        .progressViewStyle(.circular)
        .controlSize(.small)
        .help(ActivityWords.reading(model.records))
    }
}

struct ActivityRangePicker: View {
    @Environment(ActivityModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Picker(selection: $model.filter.range) {
            ForEach(ActivityFilter.Range.allCases, id: \.self) { range in
                Text(verbatim: ActivityWords.range(range)).tag(range)
            }
        } label: {
            Text("Range", bundle: .module)
        }
        .help(String(localized: "Show the records of this span of time", bundle: .module))
        .accessibilityIdentifier("agents.activity.range")
    }
}

// Every machine the trail knows, deleted and temporary ones too.
struct ActivityMachinePicker: View {
    @Environment(ActivityModel.self) private var model

    var body: some View {
        @Bindable var model = model
        MachineFilterPicker(model.machines, selection: $model.machineChoice)
    }
}

struct ActivityFromPicker: View {
    @Environment(ActivityModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Picker(selection: $model.filter.from) {
            Text("Everyone", bundle: .module).tag(ActivityFilter.From.everyone)
            Text("Agents", bundle: .module).tag(ActivityFilter.From.agents)
            Text("You", bundle: .module).tag(ActivityFilter.From.you)
            Text("OSMates", bundle: .module).tag(ActivityFilter.From.osmates)
            let clients = model.clients
            if !clients.isEmpty {
                Divider()
                ForEach(clients, id: \.self) { actor in
                    Text(verbatim: ActivityWords.client(actor)).tag(ActivityFilter.From.client(actor.client ?? ""))
                }
            }
            // A client the loaded rows no longer have stays chosen until the person changes it.
            if case .client(let name) = model.filter.from, !clients.contains(where: { $0.client == name }) {
                Text(verbatim: name).tag(model.filter.from)
            }
        } label: {
            Text("From", bundle: .module)
        }
        .help(String(localized: "Show the records of who did something", bundle: .module))
        .accessibilityIdentifier("agents.activity.from")
    }
}

struct ActivityProblemsToggle: View {
    @Environment(ActivityModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Toggle(isOn: $model.filter.problemsOnly) {
            Label {
                Text("Problems Only", bundle: .module)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
        }
        .help(
            String(localized: "Show refusals, questions, failures, changed lines and the trail’s gaps", bundle: .module)
        )
        .accessibilityIdentifier("agents.activity.problems")
    }
}

// Clears the session alone: machine, range, From, Problems Only and the search stay.
struct ActivityAllSessionsButton: View {
    @Environment(ActivityModel.self) private var model

    var body: some View {
        Button {
            model.filter.session = nil
        } label: {
            Label {
                Text("All Sessions", bundle: .module)
            } icon: {
                Image(systemName: "rectangle.stack")
            }
        }
        .help(String(localized: "Show every session’s records again", bundle: .module))
        .accessibilityIdentifier("agents.activity.allSessions")
    }
}
