import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Move to…: the volumes attached to this Mac, those no machine can go on with why, the room the copy needs, and for a
// macOS machine iCloud's sentence on a volume that can leave the Mac (ADR-0159, ADR-0132 point 6).
public struct MoveMachineSheet: View {
    public static let minimumWidth: CGFloat = 400
    public static let idealWidth: CGFloat = 460

    private let entry: LibraryEntry
    private let volumes: [MachineVolume]
    private let size: () async -> UInt64?
    private let move: (MachineVolume) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selection: MachineVolume.ID?
    @State private var needed: UInt64?

    public init(
        entry: LibraryEntry, volumes: [MachineVolume], size: @escaping () async -> UInt64?,
        move: @escaping (MachineVolume) -> Void
    ) {
        self.entry = entry
        self.volumes = volumes.filter(\.isAttached)
        self.size = size
        self.move = move
        _selection = State(initialValue: Self.firstChoice(in: volumes.filter(\.isAttached), from: entry))
    }

    public var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker(selection: $selection) {
                        ForEach(volumes) { volume in
                            Text(verbatim: volume.name)
                                .tag(Optional(volume.id))
                                .selectionDisabled(!Self.takes(volume, from: entry))
                        }
                    } label: {
                        Text("Volume", bundle: .module)
                    }
                    .accessibilityIdentifier("move.volume")
                    if let needed {
                        ReadableRow(Text("Needed", bundle: .module)) {
                            Text(verbatim: Formats.fileSize(needed))
                        }
                    }
                    if let chosen, let reason = reason(chosen) {
                        problem(reason, severity: .error)
                    }
                    if let note {
                        problem(note, severity: .warning)
                            .accessibilityIdentifier("move.iCloud")
                    }
                } header: {
                    Text("Move “\(entry.name)”", bundle: .module)
                } footer: {
                    Text(
                        "OSMates copies the machine and checks the copy before it removes the machine from where it is now. Snapshots take their own room on the other volume.",
                        bundle: .module
                    )
                    .foregroundStyle(.primary)
                }
            }
            .formStyle(.grouped)
            Divider()
            ButtonRow(alignment: .trailing) {
                Button(String(localized: "Cancel", bundle: .module), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Move", bundle: .module)) {
                    guard let chosen else { return }
                    dismiss()
                    move(chosen)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(chosen.map { reason($0) != nil } ?? true)
                .accessibilityIdentifier("move.move")
            }
            .padding()
        }
        .frame(minWidth: Self.minimumWidth, idealWidth: Self.idealWidth)
        .presentationSizing(.fitted)
        .task { needed = await size() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library.moveSheet")
    }

    private var chosen: MachineVolume? {
        volumes.first { $0.id == selection }
    }

    private var note: String? {
        guard entry.system == .macOS, let configuration = entry.configuration, let chosen else { return nil }
        return MacICloud.moveNote(configuration, to: chosen)
    }

    private func reason(_ volume: MachineVolume) -> String? {
        if Self.isCurrent(volume, of: entry) {
            return String(localized: "“\(entry.name)” is on “\(volume.name)” already.", bundle: .module)
        }
        return volume.refusalReason
    }

    private func problem(_ text: String, severity: MachineRequestProblem.Severity) -> some View {
        Label {
            Text(verbatim: text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: severity == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
        }
    }

    static func isCurrent(_ volume: MachineVolume, of entry: LibraryEntry) -> Bool {
        entry.volumeID.map { $0 == volume.id } ?? volume.isStartup
    }

    static func takes(_ volume: MachineVolume, from entry: LibraryEntry) -> Bool {
        volume.refusal == nil && !isCurrent(volume, of: entry)
    }

    // The first volume it can go on, else the one it is on.
    static func firstChoice(in volumes: [MachineVolume], from entry: LibraryEntry) -> MachineVolume.ID? {
        volumes.first { takes($0, from: entry) }?.id ?? volumes.first { isCurrent($0, of: entry) }?.id
    }
}
