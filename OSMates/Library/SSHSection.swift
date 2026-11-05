import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A library machine's SSH: the address ssh dials, the command, and a terminal or VS Code on it (ADR-0056).
struct MachineSSHSection: View {
    @Environment(LibraryModel.self) private var model
    let item: LibraryEntry

    var body: some View {
        Section("SSH") {
            LabeledContent("Address") {
                if let address = model.sshAddress(of: item) {
                    Text(address.description)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("detail.ssh.address")
                } else {
                    Text(item.canOpenSSH ? "None yet" : "Shown while the machine runs")
                        .foregroundStyle(.primary)
                        .accessibilityIdentifier("detail.ssh.address")
                }
            }
            LabeledContent("Command") {
                HStack {
                    Text(model.sshCommand(of: item))
                        .foregroundStyle(.primary)
                        .font(.body.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("detail.ssh.command")
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.sshCommand(of: item), forType: .string)
                    }
                    .help("Copy the command, to paste it into a terminal")
                    .accessibilityIdentifier("detail.ssh.copy")
                }
            }
            if !model.isSSHConfigured {
                LabeledContent {
                    Button("Set Up…") { model.requestSSHSetup() }
                        .accessibilityIdentifier("detail.ssh.setUp")
                } label: {
                    Text("ssh by Name")
                    Text("Lets ssh, scp and editors reach the machine as \(model.sshHostName(of: item)).")
                        .foregroundStyle(.primary)
                }
            }
            HStack {
                if let note {
                    Text(note)
                        .font(.callout)
                }
                Spacer()
                if model.pendingSSH == item.id {
                    ProgressView()
                        .controlSize(.small)
                }
                Button("Open in Terminal") { Task { await model.openSSH(item, in: .terminal) } }
                    .disabled(!item.canOpenSSH || model.pendingSSH != nil)
                    .accessibilityIdentifier("detail.ssh.terminal")
                if model.hasVSCode {
                    Button("Open in VS Code") { Task { await model.openSSH(item, in: .vsCode) } }
                        .disabled(!item.canOpenSSH || model.pendingSSH != nil)
                        .accessibilityIdentifier("detail.ssh.vscode")
                }
            }
        }
    }

    private var note: String? {
        guard item.canOpenSSH else {
            return item.isPaused
                ? String(localized: "Resume the machine to reach it with ssh.")
                : String(localized: "Start the machine to reach it with ssh.")
        }
        return switch item.system {
        case .macOS:
            String(
                localized:
                    "macOS needs Remote Login, in System Settings > General > Sharing in the guest, and before macOS 27 the guest agent from /Volumes/My Shared Files."
            )
        case .windows: String(localized: "Windows needs OpenSSH Server, which OSMates does not install.")
        case .linux, nil: nil
        }
    }
}

// Before VS Code, whose Remote-SSH reads ~/.ssh/config, or from Set Up…: the two lines and where the backup goes.
struct SSHIncludeSheet: View {
    @Environment(LibraryModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Let ssh Reach Your Machines by Name?")
                .font(.title2.weight(.semibold))
            Group {
                if model.sshMakesConfigFile {
                    Text("ssh, scp, rsync and VS Code read ~/.ssh/config. OSMates makes it with these two lines:")
                } else {
                    Text(
                        "ssh, scp, rsync and VS Code read ~/.ssh/config. OSMates adds these two lines at its top, after copying the file to \(model.sshBackup):"
                    )
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Text(model.sshIncludeLines)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            if !qualifiedOnly.isEmpty {
                Text(
                    "Your ssh configuration or this Mac already uses the names \(qualifiedOnly.formatted(.list(type: .and))), so those machines are reached with .osmates after their names."
                )
                .fixedSize(horizontal: false, vertical: true)
            }
            Text("Turn off ssh by Name in Settings to remove exactly those lines.")
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.cancelSSHSetup() }
                    .keyboardShortcut(.cancelAction)
                Button("Add") { Task { await model.confirmSSHSetup() } }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("ssh.include.add")
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private var qualifiedOnly: [String] {
        model.sshQualifiedOnly.map(\.machine)
    }
}
