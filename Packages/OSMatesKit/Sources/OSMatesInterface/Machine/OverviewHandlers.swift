import AppKit
import Foundation
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// What a machine's Overview, its Info inspector and a creation's detail ask of the app beside the machine's actions,
// which `LibraryHandlers` performs: a failure's buttons, panels, Settings and the library model's own requests
// (ADR-0155).
public struct OverviewHandlers {
    // A destructive one asks first (ADR-0104).
    public var recover: @MainActor (RecoveryAction) -> Void
    public var cancelCompaction: @MainActor (LibraryEntry) -> Void
    public var cancelMove: @MainActor (LibraryEntry) -> Void
    public var cancelExport: @MainActor (LibraryEntry) -> Void
    // An ISO or CDR file dropped on the Discs section (ADR-0152).
    public var insertDisc: @MainActor (URL, LibraryEntry) -> Void
    // Settings at ssh by Name, which writes the Include in ~/.ssh/config (ADR-0056).
    public var turnOnSSHByName: @MainActor () -> Void
    public var refreshInfo: @MainActor () -> Void
    // The file an interrupted creation lost, chosen in a panel or dropped (ADR-0117, ADR-0122).
    public var chooseFile: @MainActor (LibraryEntry) -> Void
    public var dropFile: @MainActor (URL, LibraryEntry) -> Void
    // Debug builds log each drop for the UI tests (ADR-0047 point 16).
    public var tookDrop: @MainActor ([URL], String) -> Void

    public init(
        recover: @escaping @MainActor (RecoveryAction) -> Void = { _ in },
        cancelCompaction: @escaping @MainActor (LibraryEntry) -> Void = { _ in },
        cancelMove: @escaping @MainActor (LibraryEntry) -> Void = { _ in },
        cancelExport: @escaping @MainActor (LibraryEntry) -> Void = { _ in },
        insertDisc: @escaping @MainActor (URL, LibraryEntry) -> Void = { _, _ in },
        turnOnSSHByName: @escaping @MainActor () -> Void = {}, refreshInfo: @escaping @MainActor () -> Void = {},
        chooseFile: @escaping @MainActor (LibraryEntry) -> Void = { _ in },
        dropFile: @escaping @MainActor (URL, LibraryEntry) -> Void = { _, _ in },
        tookDrop: @escaping @MainActor ([URL], String) -> Void = { _, _ in }
    ) {
        self.recover = recover
        self.cancelCompaction = cancelCompaction
        self.cancelMove = cancelMove
        self.cancelExport = cancelExport
        self.insertDisc = insertDisc
        self.turnOnSSHByName = turnOnSSHByName
        self.refreshInfo = refreshInfo
        self.chooseFile = chooseFile
        self.dropFile = dropFile
        self.tookDrop = tookDrop
    }
}

extension EnvironmentValues {
    @Entry public var overviewHandlers = OverviewHandlers()
}

// One of the machine's actions as a button, from the engine: its title, its help or why it is off, and its identifier.
struct MachineActionButton: View {
    @Environment(\.libraryHandlers) private var handlers
    let item: MachineActions.Item
    let entry: LibraryEntry
    var title: String?
    var identifier: String?

    // A title wider than its column wraps, and the button grows, where a push button's title would be cut.
    var body: some View {
        Button {
            handlers.perform(item.action, entry)
        } label: {
            Text(verbatim: title ?? item.action.title)
                .multilineTextAlignment(.center)
                .lineLimit(nil)
        }
        .disabled(!item.isEnabled || !handlers.isAvailable)
        .help(item.refusal.flatMap { OverviewWords.reason($0, of: entry) } ?? item.action.help)
        .accessibilityIdentifier(identifier ?? "overview.\(item.action.rawValue)")
    }
}

// A command or a key the person copies: selectable, monospaced, and Copy beside it.
struct CopyableRow: View {
    let label: Text
    let text: String
    let identifier: String

    var body: some View {
        LabeledContent {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: text)
                    .font(.body.monospaced())
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(identifier)
                Button(String(localized: "Copy", bundle: .module)) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                .help(String(localized: "Copy it, to paste it in a terminal", bundle: .module))
                .accessibilityIdentifier("\(identifier).copy")
            }
        } label: {
            label
        }
    }
}

// macOS 27 measures a grouped form's secondary text below 4.5:1 (ADR-0047 point 16).
struct ValueRow<Label: View>: View {
    let label: Label
    let value: String
    var identifier: String?

    init(_ value: String, identifier: String? = nil, @ViewBuilder label: () -> Label) {
        self.label = label()
        self.value = value
        self.identifier = identifier
    }

    var body: some View {
        LabeledContent {
            Text(verbatim: value)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .accessibilityIdentifier(identifier ?? "")
        } label: {
            label
        }
    }
}

extension ValueRow where Label == Text {
    init(_ title: String, _ value: String, identifier: String? = nil) {
        self.init(value, identifier: identifier) { Text(verbatim: title) }
    }
}
