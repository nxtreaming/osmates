import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// What the machine's filter decided lately, a window of its own beside the machine's (ADR-0086 decision 15).
@MainActor
enum NetworkActivityWindow {
    private static var shown: NSWindow?

    static func show(for model: MachineWindowModel) {
        if let shown {
            shown.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 420),
            styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = String(localized: "\(model.spec.name) Network Activity")
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: NetworkActivityView(model: model))
        window.center()
        window.setFrameAutosaveName("NetworkActivity")
        shown = window
        window.makeKeyAndOrderFront(nil)
    }
}

struct NetworkActivityView: View {
    enum Filter: Hashable {
        case all
        case refused
    }

    struct Row: Identifiable, Hashable {
        var id: UInt64
        var time: Date
        var destination: String
        var port: String
        var result: String
        var reason: String
        var rule: EgressRule?
    }

    let model: MachineWindowModel
    @State private var records: [EgressRecord] = []
    @State private var filter = Filter.all
    @State private var selection: Row.ID?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.egress?.run != .filtered {
                Text("OSMates sees this machine’s traffic only while its network access is limited.")
                    .foregroundStyle(.secondary)
                    .padding()
            }
            Table(rows, selection: $selection) {
                TableColumn("Time") { row in Text(row.time, format: .dateTime.hour().minute().second()) }
                    .width(min: 70, ideal: 80)
                TableColumn("Destination", value: \.destination)
                TableColumn("Port", value: \.port).width(min: 40, ideal: 50)
                TableColumn("Result", value: \.result).width(min: 60, ideal: 70)
                TableColumn("Reason", value: \.reason)
            }
            .contextMenu(forSelectionType: Row.ID.self) { ids in
                if let row = rows.first(where: { ids.contains($0.id) }), row.rule != nil {
                    Button("Allow…") { allow(row) }
                }
            }
            HStack {
                Picker("Show", selection: $filter) {
                    Text("All").tag(Filter.all)
                    Text("Refused").tag(Filter.refused)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                if let failure {
                    Text(failure).foregroundStyle(.red).lineLimit(1)
                }
                Spacer()
                Button("Allow…") {
                    if let row = rows.first(where: { $0.id == selection }) { allow(row) }
                }
                .disabled(rows.first(where: { $0.id == selection })?.rule == nil)
            }
            .padding(8)
        }
        .frame(minWidth: 560, minHeight: 280)
        .task {
            while !Task.isCancelled {
                records = await model.egressActivity()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var rows: [Row] {
        records.reversed().filter { $0.type == .dns || $0.type == .connection }
            .filter { filter == .all || $0.decision == .refused }
            .map { record in
                let destination = record.name ?? record.address ?? ""
                return Row(
                    id: record.seq, time: record.time, destination: destination,
                    port: record.port.map(String.init) ?? "",
                    result: record.decision == .refused ? String(localized: "Refused") : String(localized: "Allowed"),
                    reason: record.reason?.spoken ?? "",
                    rule: record.allowingRule)
            }
    }

    // Through osmatesd, as every change: the worker applies it, then osmatesd records it.
    private func allow(_ row: Row) {
        guard let rule = row.rule else { return }
        Task {
            do {
                _ = try await model.setEgress(.allow([rule]))
                failure = nil
            } catch {
                failure = Explanation(error).description
            }
        }
    }
}
