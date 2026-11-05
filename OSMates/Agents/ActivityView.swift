import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The audit trail, newest first, in a table with filters, search and a live tail (ADR-0107 points 7 and 9).
struct ActivityView: View {
    @Environment(ActivityModel.self) private var model
    @State private var isWindowVisible = false
    @State private var selection: ActivityRow.ID?
    @State private var showsInspector = true
    @State private var showsOtherMachine = false
    @State private var showsVerify = false
    // The widths and order the person gave the columns, which a table made again keeps.
    @SceneStorage("agents.activity.columns") private var columns = TableColumnCustomization<ActivityRow>()
    @FocusState private var searchFocused: Bool

    var body: some View {
        @Bindable var model = model
        Group {
            if let problem = model.problem, !model.isLoaded {
                DaemonUnavailableView(problem: problem) { await model.load() }
            } else {
                table
            }
        }
        .searchable(text: $model.filter.search, placement: .toolbar, prompt: Text("Search Activity"))
        .searchFocused($searchFocused)
        .focusedSceneValue(\.find, { searchFocused = true })
        .toolbar { toolbar }
        .inspector(isPresented: $showsInspector) {
            RecordInspector(row: model.rows.first { $0.id == selection })
                .inspectorColumnWidth(min: 240, ideal: 300, max: 420)
        }
        .sheet(isPresented: $showsOtherMachine) {
            OtherMachineSheet()
        }
        .sheet(isPresented: $showsVerify) {
            VerifyTrailSheet()
        }
        .background(WindowVisibility(isVisible: $isWindowVisible))
        #if DEBUG
            .modifier(TestActivityJournal.Probe(model: model, verifyAsked: showsVerify))
        #endif
        .task(id: model.filter.range) { await model.load() }
        // The tail runs while the section shows and some of its window is on screen, also with another app in front.
        .task(id: isWindowVisible) {
            if isWindowVisible {
                await model.tail()
            }
        }
        .task(id: model.filter) { await model.fill() }
    }

    private var table: some View {
        @Bindable var model = model
        return Table(model.rows, selection: $selection, sortOrder: $model.sortOrder, columnCustomization: $columns) {
            TableColumn("Time", value: \.sortTime) { row in
                Text(ActivityText.time(row.time))
                    .onAppear { Task { await model.rowAppeared(row) } }
            }
            .width(min: 140, ideal: 170)
            .customizationID("time")
            // Its cells load the older pages as they show.
            .disabledCustomizationBehavior(.visibility)
            TableColumn("Machine", value: \.sortMachine) { row in
                Text(ActivityText.machine(row.machine))
            }
            .width(min: 80, ideal: 120)
            .customizationID("machine")
            TableColumn("From", value: \.sortFrom) { row in
                Text(ActivityText.from(row.actor))
            }
            .width(min: 100, ideal: 180)
            .customizationID("from")
            TableColumn("Action", value: \.sortAction) { row in
                Text(ActivityText.action(row))
            }
            .width(min: 120, ideal: 220)
            .customizationID("action")
            TableColumn("Outcome", value: \.sortOutcome) { row in
                Label(ActivityText.outcome(row.outcome), systemImage: ActivityText.symbol(row.outcome))
                    .foregroundStyle(row.isProblem ? .red : .primary)
            }
            .width(min: 90, ideal: 110)
            .customizationID("outcome")
        }
        // Rows that replace the shown ones make the table again rather than diff it (ActivityModel.listing).
        .id(model.listing)
        .accessibilityLabel(AgentText.section(.activity))
        .accessibilityIdentifier("agents.activity.table")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            footer
        }
    }

    @ViewBuilder private var footer: some View {
        if let problem = model.problem {
            Label(Explanation(problem).description, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .padding(6)
                .frame(maxWidth: .infinity)
                .background(.bar)
                .accessibilityIdentifier("agents.activity.problem")
        } else if model.isCapped {
            Text("This range holds more than 100,000 records. Choose a shorter range to see the oldest.")
                .font(.caption)
                .padding(6)
                .frame(maxWidth: .infinity)
                .background(.bar)
        } else if model.isLoading {
            HStack {
                ProgressView()
                    .controlSize(.small)
                Text("Reading the trail: \(model.records) records")
                    .font(.caption)
            }
            .padding(6)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        @Bindable var model = model
        ToolbarItemGroup(placement: .primaryAction) {
            Picker("Range", selection: $model.filter.range) {
                ForEach(ActivityFilter.Range.allCases, id: \.self) { range in
                    Text(ActivityText.range(range)).tag(range)
                }
            }
            .accessibilityIdentifier("agents.activity.range")
            Menu {
                Button("All Machines") { model.filter.machine = nil }
                Divider()
                ForEach(model.library, id: \.id) { machine in
                    Button(machine.name) { model.show(machine: machine.id) }
                }
                let gone = model.goneMachines
                if !gone.isEmpty {
                    Divider()
                    ForEach(gone, id: \.self) { machine in
                        Button(
                            String(
                                localized: "\(machine.names.sorted().first ?? machine.id?.description ?? "") (deleted)")
                        ) {
                            model.filter.machine = machine
                        }
                    }
                }
                Divider()
                Button("Other Machine…") { showsOtherMachine = true }
            } label: {
                Label(machineTitle, systemImage: "desktopcomputer")
            }
            .help("Show one machine’s records")
            .accessibilityIdentifier("agents.activity.machine")
            Menu {
                Button("Everyone") { model.filter.from = .everyone }
                Button("Agents") { model.filter.from = .agents }
                Button("You") { model.filter.from = .you }
                Button("OSMates") { model.filter.from = .osmates }
                if !model.clients.isEmpty {
                    Divider()
                    ForEach(model.clients, id: \.self) { client in
                        Button {
                            model.filter.from = .client(client)
                        } label: {
                            Text(verbatim: "“\(client)”")
                        }
                    }
                }
            } label: {
                Label(fromTitle, systemImage: "person.2")
            }
            .help("Show the records of who did something")
            .accessibilityIdentifier("agents.activity.from")
            Toggle(isOn: $model.filter.problemsOnly) {
                Label("Problems Only", systemImage: "exclamationmark.triangle")
            }
            .help("Show refusals, questions, failures, changed lines and the trail’s gaps")
            .accessibilityIdentifier("agents.activity.problems")
            if model.filter.session != nil {
                Button("All Sessions", systemImage: "xmark.circle") { model.filter.session = nil }
            }
            Button("Verify Trail…", systemImage: "checkmark.shield") { showsVerify = true }
                .accessibilityIdentifier("agents.activity.verify")
            Button("Show Inspector", systemImage: "sidebar.trailing") { showsInspector.toggle() }
        }
    }

    private var machineTitle: String {
        guard let machine = model.filter.machine else { return String(localized: "All Machines") }
        return machine.names.sorted().first ?? machine.id?.description ?? ""
    }

    private var fromTitle: String {
        switch model.filter.from {
        case .everyone: String(localized: "Everyone")
        case .agents: String(localized: "Agents")
        case .you: String(localized: "You")
        case .osmates: String(localized: "OSMates")
        case .client(let name): "“\(name)”"
        }
    }
}
