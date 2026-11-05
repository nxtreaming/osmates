import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import UniformTypeIdentifiers

// Help > Collect Diagnostics…: each part with what it holds before anything is read, then each step, then the saved
// file (ADR-0100 point 14).
struct DiagnosticsSheet: View {
    @Bindable var model: DiagnosticsModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            switch model.phase {
            case .choosing, .failed:
                choosing
            case .collecting(let step):
                collecting(step)
            case .saved(let url, let bytes):
                saved(url, bytes: bytes)
            }
        }
        .frame(width: 540)
        .task { await model.load() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("diagnostics.sheet")
    }

    private var choosing: some View {
        Form {
            Section {
                Picker("Machine", selection: machine) {
                    Text("None").tag(String?.none)
                    ForEach(model.plan?.machines ?? []) { machine in
                        Text(machine.name).tag(Optional(machine.name))
                    }
                }
                .accessibilityIdentifier("diagnostics.machine")
                Picker("Logs from", selection: $model.window) {
                    ForEach(DiagnosticsRequest.windows, id: \.self) { window in
                        Text(Self.label(window)).tag(window)
                    }
                }
                .accessibilityIdentifier("diagnostics.window")
            } header: {
                Text("Collect diagnostics to attach to an issue")
            }
            Section("What goes in") {
                ForEach(DiagnosticsPart.allCases, id: \.self) { part in
                    Toggle(isOn: Binding(get: { model.isOn(part) }, set: { model.set(part, on: $0) })) {
                        Text(Self.title(part))
                        Text(detail(part))
                            .foregroundStyle(.primary)
                    }
                    .disabled(!model.isAvailable(part))
                    .accessibilityIdentifier("diagnostics.part.\(part.rawValue)")
                }
            }
            Section {
                Toggle(isOn: $model.hidesPersonalDetails) {
                    Text("Hide personal details")
                    Text(personalNote)
                        .foregroundStyle(.primary)
                }
                .accessibilityIdentifier("diagnostics.hidePersonalDetails")
            } footer: {
                Text(
                    "Never in the archive: images of any kind, disks, memory, TPM and NVRAM, clipboard and typed text, workspace and share contents, keys, tokens and passwords."
                )
                .foregroundStyle(.primary)
                .accessibilityIdentifier("diagnostics.never")
            }
            if case .failed(let reason) = model.phase {
                Text(reason)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("diagnostics.failure")
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
                    .accessibilityIdentifier("diagnostics.cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save…") { save() }
                    .disabled(!model.canSave)
                    .accessibilityIdentifier("diagnostics.save")
            }
        }
    }

    private func collecting(_ step: DiagnosticsStep) -> some View {
        VStack(spacing: 16) {
            ProgressView()
                .controlSize(.small)
            Text(step.description)
                .accessibilityIdentifier("diagnostics.step")
            Button("Cancel") { model.cancel() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("diagnostics.cancelCollection")
        }
        .padding(24)
        .frame(maxWidth: .infinity)
    }

    private func saved(_ url: URL, bytes: Int) -> some View {
        VStack(spacing: 16) {
            Text(
                "Saved \(url.lastPathComponent), \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))"
            )
            .accessibilityIdentifier("diagnostics.saved")
            Text("Attach it to an issue on GitHub; check what it holds first.")
            HStack {
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("diagnostics.done")
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("diagnostics.showInFinder")
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity)
    }

    private var machine: Binding<String?> {
        Binding(get: { model.machine }, set: { name in Task { await model.choose(machine: name) } })
    }

    private func detail(_ part: DiagnosticsPart) -> String {
        guard let row = model.plan?.row(part) else { return String(localized: "Asking osmatesd…") }
        return row.reason.map { "\(row.detail); \($0)" } ?? row.detail
    }

    private var personalNote: String {
        model.plan?.namesKnown == false
            ? String(
                localized:
                    "Your account, Mac and machine names, folders and public addresses are replaced; secrets always are. osmatesd does not answer, so the names of machines and guests are not known and stay."
            )
            : String(
                localized:
                    "Your account, Mac and machine names, folders and public addresses are replaced; secrets always are."
            )
    }

    // The save panel on the sheet, named by the request's date.
    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = model.prepareSave()
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        let model = model
        let saved = { (response: NSApplication.ModalResponse) in
            guard response == .OK, let url = panel.url else { return }
            Task { await model.save(to: url) }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: saved)
        } else {
            saved(panel.runModal())
        }
    }

    static func title(_ part: DiagnosticsPart) -> String {
        switch part {
        case .logs: String(localized: "OSMates’ logs")
        case .reports: String(localized: "Crash and resource reports")
        case .panics: String(localized: "Panic and memory reports")
        case .machines: String(localized: "Machines")
        case .guest: String(localized: "Guest logs")
        case .audit: String(localized: "Agent activity")
        }
    }

    static func label(_ window: Duration) -> String {
        let hours = Int(window.components.seconds / 3600)
        if hours == 1 { return String(localized: "The last hour") }
        return hours <= 24
            ? String(localized: "The last \(hours) hours") : String(localized: "The last \(hours / 24) days")
    }
}
