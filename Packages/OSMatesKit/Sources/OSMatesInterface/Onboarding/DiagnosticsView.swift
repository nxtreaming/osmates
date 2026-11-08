import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import UniformTypeIdentifiers

// Help > Collect Diagnostics…: each part with what it holds before anything is read, then each step, then the saved
// file, or the form again with what failed (ADR-0100 point 14).
public struct DiagnosticsView: View {
    // The form scrolls in a smaller sheet (probe P5).
    public static var minimumSize: CGSize { CGSize(width: 480, height: 420) }
    public static var idealSize: CGSize { CGSize(width: 540, height: 660) }

    @Bindable var model: DiagnosticsModel
    @Environment(\.dismiss) private var dismiss

    public init(model: DiagnosticsModel) {
        self.model = model
    }

    public var body: some View {
        VStack(spacing: 0) {
            switch model.phase {
            case .choosing, .failed:
                choosing
            case .collecting(let step):
                collecting(step)
            case .saved(let url, let bytes, let leftOut):
                saved(url, bytes: bytes, leftOut: leftOut)
            }
            Divider()
            buttons
                .padding()
        }
        .frame(
            minWidth: Self.minimumSize.width, idealWidth: Self.idealSize.width, maxWidth: .infinity,
            minHeight: Self.minimumSize.height, idealHeight: Self.idealSize.height, maxHeight: .infinity
        )
        .task { await model.load() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("diagnostics.sheet")
    }

    private var choosing: some View {
        Form {
            if case .failed(let failure) = model.phase {
                Section {
                    ExplanationView(DiagnosticsWords.explanation(of: failure))
                        .accessibilityIdentifier("diagnostics.failure")
                }
            }
            Section {
                Picker(selection: machine) {
                    Text("None", bundle: .module).tag(VirtualMachineID?.none)
                    ForEach(model.plan?.machines ?? []) { machine in
                        Text(verbatim: machine.name).tag(Optional(machine.id))
                    }
                } label: {
                    Text("Machine", bundle: .module)
                }
                .accessibilityIdentifier("diagnostics.machine")
                Picker(selection: window) {
                    ForEach(DiagnosticsRequest.windows, id: \.self) { window in
                        Text(verbatim: DiagnosticsWords.window(window)).tag(window)
                    }
                } label: {
                    Text("Logs from", bundle: .module)
                }
                .accessibilityIdentifier("diagnostics.window")
            } header: {
                Text("Collect Diagnostics", bundle: .module)
            } footer: {
                Text("One archive of text on this Mac, to attach to an issue on GitHub.", bundle: .module)
                    .foregroundStyle(.primary)
            }
            Section {
                ForEach(DiagnosticsPart.allCases, id: \.self) { part in
                    Toggle(isOn: Binding(get: { model.isOn(part) }, set: { model.set(part, on: $0) })) {
                        Text(verbatim: DiagnosticsWords.title(of: part))
                        Text(verbatim: detail(part))
                            .foregroundStyle(.primary)
                    }
                    .disabled(!model.isAvailable(part))
                    .accessibilityIdentifier("diagnostics.part.\(part.rawValue)")
                }
            } header: {
                Text("What Goes In", bundle: .module)
            }
            Section {
                Toggle(isOn: $model.hidesPersonalDetails) {
                    Text("Hide personal details", bundle: .module)
                    Text(verbatim: DiagnosticsWords.personalNote(namesKnown: model.plan?.namesKnown != false))
                        .foregroundStyle(.primary)
                }
                .accessibilityIdentifier("diagnostics.hidePersonalDetails")
            }
            Section {
                Text(
                    "Images of any kind, disks, memory, TPM and NVRAM, clipboard and typed text, workspace and share contents, keys, tokens and passwords.",
                    bundle: .module
                )
                .accessibilityIdentifier("diagnostics.never")
            } header: {
                Text("Never in the Archive", bundle: .module)
            }
        }
        .formStyle(.grouped)
    }

    private func collecting(_ step: DiagnosticsStep) -> some View {
        ProgressView {
            Text(verbatim: DiagnosticsWords.step(step, machine: model.machineName))
                .accessibilityIdentifier("diagnostics.step")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func saved(_ url: URL, bytes: Int, leftOut: [DiagnosticsLeftOut]) -> some View {
        Form {
            Section {
                ReadableRow(Text("File", bundle: .module)) {
                    Text(verbatim: url.lastPathComponent)
                        .accessibilityIdentifier("diagnostics.saved")
                }
                ReadableRow(Text("Size", bundle: .module)) {
                    Text(verbatim: Formats.fileSize(UInt64(max(bytes, 0))))
                }
            } header: {
                Text("Diagnostics Saved", bundle: .module)
            } footer: {
                Text("Look at it before you attach it to a GitHub issue.", bundle: .module)
                    .foregroundStyle(.primary)
            }
            if !leftOut.isEmpty {
                Section {
                    ForEach(leftOut, id: \.self) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: item.what)
                            Text(verbatim: item.why)
                                .font(.callout)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(Text(verbatim: item.what))
                        .accessibilityValue(Text(verbatim: item.why))
                    }
                } header: {
                    Text("Left Out", bundle: .module)
                }
                .accessibilityIdentifier("diagnostics.leftOut")
            }
        }
        .formStyle(.grouped)
    }

    // Save… is the default while it can save; Show in Finder once it saved. Escape cancels or closes.
    @ViewBuilder private var buttons: some View {
        HStack {
            Spacer()
            switch model.phase {
            case .choosing, .failed:
                Button(role: .cancel) {
                    dismiss()
                } label: {
                    Text("Cancel", bundle: .module)
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("diagnostics.cancel")
                Button {
                    save()
                } label: {
                    Text("Save…", bundle: .module)
                }
                .keyboardShortcut(model.canSave ? KeyboardShortcut.defaultAction : nil)
                .disabled(!model.canSave)
                .accessibilityIdentifier("diagnostics.save")
            case .collecting:
                Button(role: .cancel) {
                    model.cancel()
                } label: {
                    Text("Cancel", bundle: .module)
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("diagnostics.cancelCollection")
            case .saved(let url, _, _):
                Button {
                    dismiss()
                } label: {
                    Text("Done", bundle: .module)
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("diagnostics.done")
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } label: {
                    Text("Show in Finder", bundle: .module)
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("diagnostics.showInFinder")
            }
        }
    }

    private var machine: Binding<VirtualMachineID?> {
        Binding(get: { model.machine }, set: { id in Task { await model.choose(machine: id) } })
    }

    private var window: Binding<Duration> {
        Binding(get: { model.window }, set: { window in Task { await model.choose(window: window) } })
    }

    private func detail(_ part: DiagnosticsPart) -> String {
        guard let row = model.plan?.row(part) else { return DiagnosticsWords.asking }
        return row.reason.map { "\(row.detail); \($0)" } ?? row.detail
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
}
