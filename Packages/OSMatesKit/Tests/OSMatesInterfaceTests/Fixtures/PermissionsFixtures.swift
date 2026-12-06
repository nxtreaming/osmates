import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import SwiftUI
import Testing

@testable import OSMatesInterface
@testable import OSMatesPresentation

// Synthetic agents, grants and questions keep personal data out of screenshots.
@MainActor
enum PermissionsFixtures {
    static let now = Date(timeIntervalSince1970: 1_794_045_600)
    static let claude = AgentClient(
        key: "identifier \"com.anthropic.claude-code\" and certificate leaf[subject.OU] = Q6L2SF6YDW", kind: .team,
        name: "claude-code", organization: "Anthropic PBC",
        signer: "Developer ID Application: Anthropic PBC (Q6L2SF6YDW)", executable: "/Users/alex/.local/bin/claude",
        reportedName: "claude-code")
    static let codex = AgentClient(
        key: "identifier \"codex\" and certificate leaf[subject.OU] = 2DC432GLL2", kind: .team, name: "codex",
        organization: "OpenAI OpCo, LLC", signer: "Developer ID Application: OpenAI OpCo, LLC (2DC432GLL2)",
        executable: "/opt/homebrew/bin/codex", reportedName: "codex-mcp-client")
    static let debian = VirtualMachineID()
    static let ubuntu = VirtualMachineID()
    static let ubuntuClone = VirtualMachineID()
    static let fedora = VirtualMachineID()
    static let windows = VirtualMachineID()
    static let alpine = VirtualMachineID()
    static let session = AgentSessionID.process(MachineOwner(processIdentifier: 4242, startedAt: now))
    static let names: [VirtualMachineID: String] = [
        debian: "debian", ubuntu: "ubuntu", ubuntuClone: "ubuntu-2", fedora: "fedora", windows: "windows-11",
        alpine: "alpine",
    ]
    static let library: [(id: VirtualMachineID, name: String)] = [
        (debian, "debian"), (ubuntu, "ubuntu"), (fedora, "fedora"), (windows, "windows-11"), (alpine, "alpine"),
    ]

    static func grant(
        _ client: AgentClient, _ target: PermissionTarget, _ scopes: Set<AgentScope>, hours: Double? = nil,
        folders: [FolderAllowance] = [], needsConfirmation: Bool = false
    ) -> PermissionGrant {
        PermissionGrant(
            clientKey: client.key, target: target, scopes: scopes, folders: folders,
            grantedAt: now.addingTimeInterval(-3600), expiresAt: hours.map { now.addingTimeInterval($0 * 3600) },
            needsConfirmation: needsConfirmation)
    }

    static func question(
        _ sequence: UInt64, _ client: AgentClient, _ subject: ApprovalSubject,
        transport: AgentSession.Transport = .mcp
    ) -> ApprovalRequest {
        ApprovalRequest(
            sequence: sequence, client: client, session: session, transport: transport, subject: subject,
            createdAt: now)
    }

    static let useWindows = question(
        1, codex,
        .grant(
            GrantQuestion(
                target: .machine(windows), machineName: "windows-11", needed: [.observe, .input],
                offered: Set(AgentScope.allCases),
                shares: [SharedFolder(name: "Projects", folder: URL(filePath: "/Users/alex/Projects"))],
                administrator: "alex")))
    static let copyFromDebian = question(
        2, claude,
        .copy(
            CopyQuestion(
                direction: .toMac, machine: debian, machineName: "debian", guestPath: "/home/alex/build/report.pdf",
                hostPath: "/Users/alex/Downloads/report.pdf", folder: "/Users/alex/Downloads")))

    // This Mac's two questions, and a paired Mac's.
    static let waiting = [
        WaitingQuestion(useWindows), WaitingQuestion(copyFromDebian),
        WaitingQuestion(
            question(3, claude, .useAgain(machine: VirtualMachineID(), name: "macos-26")), mac: RemoteDeviceID(),
            macName: "Mac mini"),
    ]

    static var permissions: AgentPermissions {
        AgentPermissions(
            clients: [
                KnownClient(client: claude, firstSeen: now.addingTimeInterval(-86400 * 12), lastSeen: now),
                KnownClient(
                    client: codex, firstSeen: now.addingTimeInterval(-86400 * 3),
                    lastSeen: now.addingTimeInterval(-600),
                    profile: .operator),
            ],
            grants: [
                grant(claude, .machine(debian), [.observe, .input, .execUser]),
                grant(
                    claude, .machine(debian), [.hostTransfer], hours: 5,
                    folders: [FolderAllowance(path: "/Users/alex/Projects", readOnly: true)]),
                grant(claude, .machine(ubuntu), [.observe, .input], hours: 20),
                grant(claude, .newMachines, [.lifecycle]),
                grant(codex, .machine(fedora), [.observe, .guestFiles], hours: 8),
                grant(codex, .machine(debian), [], needsConfirmation: true),
                grant(codex, .machine(debian), [.observe]),
            ],
            questions: [useWindows, copyFromDebian], machineNames: names,
            creatorAccess: [
                CreatorAccess(machine: ubuntuClone, client: claude.key, scopes: [.observe, .input], origin: ubuntu),
                CreatorAccess(machine: fedora, client: codex.key, scopes: []),
            ])
    }

    static func model(_ permissions: AgentPermissions = permissions) async throws -> PermissionsModel {
        let now = now
        let model = PermissionsModel(access: FakeAgentAccess(permissions), now: { now })
        await model.load()
        try #require(model.isLoaded)
        return model
    }

    // Each kind of question, and a paired Mac's, with the Mac's name.
    static func questions() -> [(String, ApprovalRequest, String?)] {
        let forward = try? PortForward(parsing: "8080:80")
        let unsigned = AgentClient(
            key: "path:/Users/alex/bin/agent-helper", kind: .unsigned, name: "agent-helper",
            executable: "/Users/alex/bin/agent-helper")
        return [
            ("use-machine", useWindows, nil),
            (
                "create-machines",
                question(
                    3, claude,
                    .grant(
                        GrantQuestion(
                            target: .newMachines, machineName: nil, needed: [.lifecycle], offered: [.lifecycle]))),
                nil
            ),
            (
                "copy-to-machine",
                question(
                    4, claude,
                    .copy(
                        CopyQuestion(
                            direction: .toGuest, machine: debian, machineName: "debian",
                            guestPath: "/home/alex/notes.txt", hostPath: "/Users/alex/Documents/notes.txt"))),
                nil
            ),
            ("copy-to-mac", copyFromDebian, nil),
            (
                "read-file",
                question(
                    5, claude, .hostFile(path: "/Users/alex/Downloads/debian-13-arm64.qcow2", purpose: "vm_create")),
                nil
            ),
            ("delete", question(6, codex, .deleteMachine(machine: fedora, name: "fedora", snapshots: 3)), nil),
            ("use-again", question(7, claude, .useAgain(machine: ubuntu, name: "ubuntu"), transport: .command), nil),
            (
                "forward-ports",
                question(
                    8, codex,
                    .forward(
                        ForwardQuestion(
                            machine: debian, machineName: "debian", forwards: forward.map { [$0] } ?? []))),
                nil
            ),
            ("paired-mac", useWindows, "Mac mini"),
            (
                "unsigned",
                question(
                    9, unsigned,
                    .grant(
                        GrantQuestion(
                            target: .machine(ubuntu), machineName: "ubuntu", needed: [.observe],
                            offered: Set(AgentScope.allCases)))),
                nil
            ),
        ]
    }
}
