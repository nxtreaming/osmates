import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import UniformTypeIdentifiers

// The clipboard on Windows machines, and shares on every machine (ADR-0043, ADR-0045, ADR-0082). The worker opens a
// share's folder, so macOS may ask the person about OSMatesWorker.
struct SharingPane: View {
    let model: MachineSettingsModel
    @State private var showsImporter = false
    @State private var selectedShare: String?

    var body: some View {
        Form {
            Section("Clipboard") {
                if model.offersClipboard, let machine = model.configuration {
                    Picker(
                        "Share the Clipboard",
                        selection: Binding(
                            get: { machine.clipboard },
                            set: { sharing in Task { await model.setClipboard(sharing) } })
                    ) {
                        ForEach(ClipboardSharing.allCases, id: \.self) { sharing in
                            Text(SettingsText.clipboard(sharing)).tag(sharing)
                        }
                    }
                    .accessibilityIdentifier("settings.clipboard")
                    ErrorText(error: model.error(of: .clipboard))
                } else {
                    Text("Available for Windows machines.")
                        .foregroundStyle(.secondary)
                }
            }
            Section("Shared Folders") {
                if model.offersShares {
                    List(selection: $selectedShare) {
                        ForEach(model.shares) { row in
                            ShareRowView(row: row, model: model)
                                .tag(row.id)
                        }
                    }
                    .frame(minHeight: 120)
                    .accessibilityLabel("Shared Folders")
                    HStack(spacing: 0) {
                        Button {
                            showsImporter = true
                        } label: {
                            Image(systemName: "plus")
                        }
                        .accessibilityLabel(Text("Add Shared Folder"))
                        Button {
                            if let name = selectedShare { Task { await model.removeShare(name) } }
                        } label: {
                            Image(systemName: "minus")
                        }
                        .disabled(selectedShare == nil)
                        .accessibilityLabel(Text("Remove Shared Folder"))
                        Spacer()
                    }
                    .buttonStyle(.borderless)
                    ErrorText(error: model.error(of: .newShare))
                    if model.error(of: .newShare) != nil {
                        Text(
                            "If macOS denied the folder, allow OSMatesWorker in System Settings > Privacy & Security > Files and Folders."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Text("OSMatesWorker may ask for access to a folder you add.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Shared folders are available for machines in the library.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $showsImporter, allowedContentTypes: [.folder]) { result in
            guard case .success(let folder) = result else { return }
            Task { await model.addShare(folder: folder) }
        }
    }
}

struct ShareRowView: View {
    let row: MachineSettingsModel.ShareRow
    let model: MachineSettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(row.share.name)
                Text(row.share.folder.path(percentEncoded: false))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if row.id == model.addingShare?.name.lowercased() {
                    Text("Adding…")
                        .foregroundStyle(.secondary)
                } else if row.isApplying {
                    Text("Applying…")
                        .foregroundStyle(.secondary)
                } else {
                    Toggle(
                        "Read Only",
                        isOn: Binding(
                            get: { row.share.readOnly },
                            set: { readOnly in Task { await model.setReadOnly(readOnly, of: row.share.name) } }))
                }
            }
            if let problem = row.problem {
                Text(problem)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if let unmounted = row.unmounted {
                Text("The guest has not mounted it: \(unmounted)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ErrorText(error: model.error(of: .share(row.id)))
        }
    }
}
