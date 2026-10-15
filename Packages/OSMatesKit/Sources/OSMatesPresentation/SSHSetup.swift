import Foundation
import OSMatesDomain

// What the library's SSH needs of the Mac, as closures the app's composition root makes over its adapters: the
// include in ~/.ssh/config, Terminal, VS Code and the Mac's networks (ADR-0056).
public struct SSHSetup: Sendable {
    public enum IncludeStatus: Equatable, Sendable {
        case installed
        // The person wrote the include, so it is theirs to remove.
        case installedByHand
        case notInstalled
        // There is no ~/.ssh/config: install makes it.
        case noFile
        case unreadable(String)
    }

    public struct Networks: Sendable {
        public var subnets: [IPv4Subnet]
        public var addresses: [IPv4Address]

        public init(subnets: [IPv4Subnet], addresses: [IPv4Address]) {
            self.subnets = subnets
            self.addresses = addresses
        }
    }

    // The lines install puts at the top of ~/.ssh/config, those of the file it makes when there is none, and where
    // it copies an existing file first.
    public var includeLines: String
    public var createdLines: String
    public var backup: String
    // The CLI's full path, quoted for a shell, which the command shows while the include is missing.
    public var command: String
    public var includeStatus: @Sendable () -> IncludeStatus
    public var install: @Sendable () throws -> Void
    public var uninstall: @Sendable () throws -> Void
    public var openTerminal: @MainActor @Sendable (_ machine: String) throws -> Void
    public var openVSCode: @Sendable (_ host: String, _ home: String) async throws -> Void
    public var vsCodeAvailable: @Sendable () -> Bool
    public var macNetworks: @Sendable () -> Networks

    public init(
        includeLines: String, createdLines: String, backup: String, command: String,
        includeStatus: @escaping @Sendable () -> IncludeStatus, install: @escaping @Sendable () throws -> Void,
        uninstall: @escaping @Sendable () throws -> Void,
        openTerminal: @escaping @MainActor @Sendable (_ machine: String) throws -> Void,
        openVSCode: @escaping @Sendable (_ host: String, _ home: String) async throws -> Void,
        vsCodeAvailable: @escaping @Sendable () -> Bool, macNetworks: @escaping @Sendable () -> Networks
    ) {
        self.includeLines = includeLines
        self.createdLines = createdLines
        self.backup = backup
        self.command = command
        self.includeStatus = includeStatus
        self.install = install
        self.uninstall = uninstall
        self.openTerminal = openTerminal
        self.openVSCode = openVSCode
        self.vsCodeAvailable = vsCodeAvailable
        self.macNetworks = macNetworks
    }
}
