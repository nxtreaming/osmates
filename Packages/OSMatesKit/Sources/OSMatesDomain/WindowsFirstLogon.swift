import Foundation

// The first logon's steps, by the name a failed one leaves in the record, which holds Setup's shutdown back (ADR-0072).
public enum WindowsFirstLogonStep: String, CaseIterable, Hashable, Sendable {
    case bootManager = "boot-manager"
    case power
    case password
    // The set's drivers by their folders, and one without a case of its own.
    case viogpudo
    case netkvm
    case viofs
    case driver
    case winFsp = "winfsp"
    case sharesProgram = "virtiofs"
    case sharesService = "shares-service"
    case agent
    case display
    case keyboards
    case region
    case secureBoot = "secure-boot"
    case edition

    // What the step does, after "could not".
    public var task: String {
        switch self {
        case .bootManager: "set the boot manager's options"
        case .power: "set the power options"
        case .password: "set the account's password never to expire"
        case .viogpudo: "install viogpudo, the virtio GPU's display driver"
        case .netkvm: "install NetKVM, the network driver"
        case .viofs: "install viofs, the shared folders' driver"
        case .driver: "install a virtio driver"
        case .winFsp: "install WinFsp"
        case .sharesProgram: "copy virtiofs.exe"
        case .sharesService: "set up the VirtIO-FS service"
        case .agent: "install the guest agent"
        case .display: "show the virtio GPU's display alone"
        case .keyboards: "set the account's keyboards"
        case .region: "set the region's format"
        case .secureBoot: "ask Windows for Secure Boot's servicing"
        case .edition: "upgrade Windows to the chosen edition"
        }
    }

    init(driver: WindowsDriver) {
        self = Self(rawValue: driver.folder) ?? .driver
    }

    // pnputil's 259 keeps the driver in the store, msiexec's 1638 keeps another WinFsp; 1641 and 3010 finish later.
    var successes: [Int32] {
        switch self {
        case .viogpudo, .netkvm, .viofs, .driver: [0, 259, 1641, 3010]
        case .winFsp: [0, 1638, 1641, 3010]
        default: [0]
        }
    }
}

public enum WindowsFirstLogon {
    // Setup's folder, which only administrators write.
    public static let record = "C:\\Windows\\Setup\\osmates-first-logon.txt"

    static let shutdown = "cmd.exe /c if not exist \"\(record)\" shutdown.exe /s /t 0"

    static let drives = "D E F G H I J K L M N O P Q R S T U V W X Y Z"

    // The record as LocalSystem reads it through the agent: nothing while every step passed.
    public static let readsTheRecord = GuestCommand(
        [WindowsGuestTool.cmd.path, "/c", "if", "exist", record, "type", record],
        environment: WindowsGuestTool.environment, timeout: .seconds(30), outputLimit: 4096)

    // The first line that names a step; any other line is the guest's and is left out.
    public static func failedStep(in output: Data) -> WindowsFirstLogonStep? {
        String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline).lazy.compactMap {
            WindowsFirstLogonStep(rawValue: $0.trimmingCharacters(in: .whitespaces))
        }.first
    }

    // Windows runs every command whatever the one before returned, so each one judges its own exit code.
    static func command(_ command: String, of step: WindowsFirstLogonStep) -> String {
        "cmd.exe /v:on /c (\(command)) & \(recording(step, from: "!errorlevel!"))"
    }

    // Setup gives the disc a drive letter of its own choosing; a file on none of them fails the step.
    static func command(onItsDisc file: String, _ command: String, of step: WindowsFirstLogonStep) -> String {
        "cmd.exe /v:on /c set rc=missing& (for %d in (\(drives)) do @if exist %d:\\\(file) (\(command) & "
            + "set rc=!errorlevel!)) & \(recording(step, from: "!rc!"))"
    }

    private static func recording(_ step: WindowsFirstLogonStep, from code: String) -> String {
        step.successes.map { "if \(code) neq \($0) " }.joined() + "(echo \(step.rawValue))>>\"\(record)\""
    }
}
