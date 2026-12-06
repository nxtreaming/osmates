import AppKit
import OSMatesTesting
import SwiftUI

@testable import OSMatesInterface

// What a pane drawn at full height under audit styles reports: the entries it marks, and each toggle, picker and
// labeled row with the entry it is in (ADR-0217, ADR-0219). The accessibility tree can't stand in: it is empty off
// screen without a client.
@MainActor
final class IndexReport<Entry: SettingsIndexEntry> {
    var items: Set<Entry> = []
    var findings: [AuditFinding] = []

    // A toggle, picker or labeled row in no entry.
    var outside: [AuditFinding] {
        findings.filter { $0.item == nil }
    }

    // Entries that cover more than one toggle; a record's toggles are one per record.
    var sharedToggles: [AnyHashable] {
        let toggles = Dictionary(grouping: findings.filter { $0.kind == .toggle }.compactMap(\.item)) { $0 }
        return toggles.filter { $0.value.count > 1 }.map(\.key)
    }

    static func drawn(_ pane: AnyView) async throws -> IndexReport {
        let report = IndexReport()
        let width = SettingsWindowSize.pane
        let host = NSHostingView(
            rootView:
                pane
                .toggleStyle(AuditToggleStyle())
                .labeledContentStyle(AuditLabeledContentStyle())
                .onPreferenceChange(SettingsItemsKey<Entry>.self) { items in
                    MainActor.assumeIsolated { report.items = items }
                }
                .onPreferenceChange(AuditKey.self) { found in MainActor.assumeIsolated { report.findings = found } }
                .frame(width: width))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: max(host.fittingSize.height, 400)),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }
        try await ViewSettling.settle(host) { Drawn(items: report.items, findings: report.findings) }
        return report
    }

    private struct Drawn: Equatable {
        let items: Set<Entry>
        let findings: [AuditFinding]
    }
}

struct AuditFinding: Equatable {
    enum Kind {
        case toggle, recordToggle, labeledRow
    }

    let kind: Kind
    let item: AnyHashable?
}

private struct AuditKey: PreferenceKey {
    static var defaultValue: [AuditFinding] { [] }

    static func reduce(value: inout [AuditFinding], nextValue: () -> [AuditFinding]) {
        value += nextValue()
    }
}

// Toggle and LabeledContent draw as the next style would; pickers, text fields and value rows come through
// LabeledContent.
private struct AuditToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        AuditedToggle(configuration: configuration)
    }

    private struct AuditedToggle: View {
        let configuration: ToggleStyleConfiguration
        @Environment(\.settingsItem) private var item
        @Environment(\.settingsRecords) private var isRecord

        var body: some View {
            Toggle(configuration)
                .preference(
                    key: AuditKey.self, value: [AuditFinding(kind: isRecord ? .recordToggle : .toggle, item: item)])
        }
    }
}

private struct AuditLabeledContentStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        AuditedRow(configuration: configuration)
    }

    private struct AuditedRow: View {
        let configuration: LabeledContentStyleConfiguration
        @Environment(\.settingsItem) private var item

        var body: some View {
            LabeledContent(configuration)
                .preference(key: AuditKey.self, value: [AuditFinding(kind: .labeledRow, item: item)])
        }
    }
}
