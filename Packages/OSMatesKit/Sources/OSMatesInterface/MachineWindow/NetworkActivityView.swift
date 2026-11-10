import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// What the machine's filter decided lately, newest first: a table whose columns the person may hide and reorder, the
// filter below it, and Allow… for a refusal, which shows the rule in a sheet before it adds it (ADR-0086 decision 15).
public struct NetworkActivityView: View {
    public static let defaultSize = CGSize(width: 720, height: 420)

    @Bindable private var model: NetworkActivityModel
    private let machine: String
    @AppStorage("NetworkActivityColumns") private var savedColumns = Data()
    @State private var columns = TableColumnCustomization<NetworkActivityModel.Row>()

    public init(model: NetworkActivityModel, machine: String) {
        self.model = model
        self.machine = machine
    }

    public var body: some View {
        VStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Picker(selection: $model.filter) {
                    Text("All", bundle: .module).tag(NetworkActivityModel.Filter.all)
                    Text("Refused", bundle: .module).tag(NetworkActivityModel.Filter.refused)
                } label: {
                    Text("Show", bundle: .module)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                Spacer()
                Button {
                    model.askToAllow(model.selection)
                } label: {
                    Text("Allow…", bundle: .module)
                }
                .disabled(model.selectedRow?.rule == nil)
                .help(Text("Add a rule that lets the selected destination through", bundle: .module))
                .accessibilityIdentifier("network.allow")
            }
            .padding(8)
        }
        .frame(minWidth: 480, minHeight: 240)
        .sheet(item: $model.allowing) { row in
            AllowDestinationSheet(model: model, row: row, machine: machine)
        }
        .task { await model.follow() }
        .onAppear {
            let saved = try? JSONDecoder().decode(
                TableColumnCustomization<NetworkActivityModel.Row>.self, from: savedColumns)
            if let saved {
                columns = saved
            }
        }
        .onChange(of: columns) { _, columns in
            savedColumns = (try? JSONEncoder().encode(columns)) ?? Data()
        }
    }

    @ViewBuilder private var content: some View {
        switch model.empty {
        case .notLimited?:
            ContentUnavailableView {
                Label {
                    Text(NetworkActivityWords.notShown)
                } icon: {
                    Image(systemName: "network")
                }
            } description: {
                Text(NetworkActivityWords.notLimited)
            }
        case .noRefusals?:
            ContentUnavailableView {
                Label {
                    Text(NetworkActivityWords.noRefusals)
                } icon: {
                    Image(systemName: "checkmark.circle")
                }
            } description: {
                Text(NetworkActivityWords.noRefusalsDetail)
            }
        case .noTraffic?:
            ContentUnavailableView {
                Label {
                    Text(NetworkActivityWords.noTraffic)
                } icon: {
                    Image(systemName: "network")
                }
            } description: {
                Text(NetworkActivityWords.noTrafficDetail)
            }
        case nil:
            table
        }
    }

    private var table: some View {
        Table(model.rows, selection: $model.selection, columnCustomization: $columns) {
            TableColumn(Text("Time", bundle: .module)) { row in
                Text(row.time, format: .dateTime.hour().minute().second())
            }
            .width(min: 64, ideal: 80)
            .customizationID("time")
            TableColumn(Text("Destination", bundle: .module), value: \.destination)
                .width(min: 120, ideal: 220)
                .customizationID("destination")
            TableColumn(Text("Port", bundle: .module)) { row in
                Text(verbatim: row.port.map(String.init) ?? "")
            }
            .width(min: 36, ideal: 48)
            .customizationID("port")
            TableColumn(Text("Result", bundle: .module)) { row in
                Label {
                    Text(NetworkActivityWords.result(row.result))
                } icon: {
                    Image(systemName: NetworkActivityWords.symbol(row.result))
                }
            }
            .width(min: 72, ideal: 90)
            .customizationID("result")
            TableColumn(Text("Reason", bundle: .module)) { row in
                let reason = row.reason.map(NetworkActivityWords.reason) ?? ""
                Text(reason)
                    .help(reason)
            }
            .width(min: 120, ideal: 260)
            .customizationID("reason")
        }
        .contextMenu(forSelectionType: NetworkActivityModel.Row.ID.self) { ids in
            let row = model.rows.first { ids.contains($0.id) }
            Button {
                model.askToAllow(row?.id)
            } label: {
                Text("Allow…", bundle: .module)
            }
            .disabled(row?.rule == nil)
        } primaryAction: { ids in
            model.askToAllow(ids.first)
        }
        .accessibilityIdentifier("network.activity")
    }
}

// The rule Allow… adds, said in words and given as Machine Settings lists it. Allow is not the default button, so
// Return adds nothing; the sheet keeps osmatesd's refusal in place.
struct AllowDestinationSheet: View {
    @Bindable var model: NetworkActivityModel
    let row: NetworkActivityModel.Row
    let machine: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let rule = row.rule {
                Text(NetworkActivityWords.allowQuestion(rule))
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                Text(NetworkActivityWords.allowMessage(machine: machine))
                    .fixedSize(horizontal: false, vertical: true)
                GroupBox {
                    Text(verbatim: rule.description)
                        .monospaced()
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let failure = model.allowFailure {
                ExplanationView(failure)
            }
            HStack {
                if model.isAllowing {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(Text("Adding the Rule", bundle: .module))
                }
                Spacer()
                Button(role: .cancel) {
                    model.cancelAllow()
                } label: {
                    Text("Cancel", bundle: .module)
                }
                .keyboardShortcut(.cancelAction)
                .disabled(model.isAllowing)
                Button {
                    Task { await model.allow() }
                } label: {
                    Text("Allow", bundle: .module)
                }
                .disabled(model.isAllowing)
            }
        }
        .padding(20)
        .frame(minWidth: 360, idealWidth: 420, maxWidth: 520)
        .interactiveDismissDisabled(model.isAllowing)
    }
}
