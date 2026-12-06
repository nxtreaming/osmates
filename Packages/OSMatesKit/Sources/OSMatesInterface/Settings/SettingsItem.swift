import Foundation
import SwiftUI

// What the Settings window's search finds: a setting, or a section of them, in its pane's order (ADR-0217).
public enum SettingsItem: String, SettingsIndexEntry {
    case menuBarExtra, quitChoice, backgroundService
    case edition, signIn, coverage, editionFeatures
    case agentApps
    case commandLineLink, commandLinePath, sshByName, sshQualifiedNames
    case remoteThisMac, remoteThisNetwork, pairedMacs, tailnetBrowser, cloudClients, remoteTokens
    case backUpMachines, downloadedImages
    case version, automaticChecks, automaticDownloads, betaVersions, newerRelease, checkNow
    case crashReports, usageStatistics, sentReports

    public var pane: SettingsPane {
        switch self {
        case .menuBarExtra, .quitChoice, .backgroundService: .general
        case .edition, .signIn, .coverage, .editionFeatures: .account
        case .agentApps: .agents
        case .commandLineLink, .commandLinePath, .sshByName, .sshQualifiedNames: .commandLine
        case .remoteThisMac, .remoteThisNetwork, .pairedMacs, .tailnetBrowser, .cloudClients, .remoteTokens: .remote
        case .backUpMachines, .downloadedImages: .storage
        case .version, .automaticChecks, .automaticDownloads, .betaVersions, .newerRelease, .checkNow: .updates
        case .crashReports, .usageStatistics, .sentReports: .privacy
        }
    }

    public var kind: SettingsEntryKind {
        switch self {
        case .menuBarExtra, .quitChoice, .commandLineLink, .commandLinePath, .sshByName, .backUpMachines, .version,
            .automaticChecks, .automaticDownloads, .betaVersions, .crashReports, .usageStatistics:
            .row
        case .backgroundService, .edition, .signIn, .coverage, .editionFeatures, .agentApps, .sshQualifiedNames,
            .remoteThisMac, .remoteThisNetwork, .pairedMacs, .tailnetBrowser, .cloudClients, .remoteTokens,
            .downloadedImages, .newerRelease, .checkNow, .sentReports:
            .section
        }
    }

    // The label the pane shows, but for Agent Apps, whose sections have none of their own, and Add to the PATH, whose
    // label names a folder found at run time.
    public var title: LocalizedStringResource {
        switch self {
        case .menuBarExtra: LocalizedStringResource("Show OSMates in the menu bar", bundle: Self.bundle)
        case .quitChoice: LocalizedStringResource("When you quit a machine", bundle: Self.bundle)
        case .backgroundService: LocalizedStringResource("Background Service", bundle: Self.bundle)
        case .edition: LocalizedStringResource("Edition", bundle: Self.bundle)
        case .signIn: LocalizedStringResource("Account", bundle: Self.bundle)
        case .coverage: LocalizedStringResource("Coverage", bundle: Self.bundle)
        case .editionFeatures: LocalizedStringResource("What Pro and Team Add", bundle: Self.bundle)
        case .agentApps: LocalizedStringResource("Agent Apps", bundle: Self.bundle)
        case .commandLineLink: LocalizedStringResource("osmates in Terminal", bundle: Self.bundle)
        case .commandLinePath: LocalizedStringResource("Add to the PATH", bundle: Self.bundle)
        case .sshByName: LocalizedStringResource("ssh by Name", bundle: Self.bundle)
        case .sshQualifiedNames: LocalizedStringResource("Reached with .osmates", bundle: Self.bundle)
        case .remoteThisMac: LocalizedStringResource("Serve MCP over HTTP on this Mac", bundle: Self.bundle)
        case .remoteThisNetwork: LocalizedStringResource("Let your other Macs connect", bundle: Self.bundle)
        case .pairedMacs: LocalizedStringResource("Paired Macs", bundle: Self.bundle)
        case .tailnetBrowser: LocalizedStringResource("Let browsers in your tailnet sign in", bundle: Self.bundle)
        case .cloudClients: LocalizedStringResource("Let cloud clients connect", bundle: Self.bundle)
        case .remoteTokens: LocalizedStringResource("Tokens", bundle: Self.bundle)
        case .backUpMachines: LocalizedStringResource("Back up machines with Time Machine", bundle: Self.bundle)
        case .downloadedImages: LocalizedStringResource("Downloaded Images", bundle: Self.bundle)
        case .version: LocalizedStringResource("Version", bundle: Self.bundle)
        case .automaticChecks: LocalizedStringResource("Check for updates automatically", bundle: Self.bundle)
        case .automaticDownloads:
            LocalizedStringResource("Download and install updates automatically", bundle: Self.bundle)
        case .betaVersions: LocalizedStringResource("Include beta versions", bundle: Self.bundle)
        case .newerRelease: LocalizedStringResource("Newer Release", bundle: Self.bundle)
        case .checkNow: LocalizedStringResource("Check Now", bundle: Self.bundle)
        case .crashReports: LocalizedStringResource("Send crash reports", bundle: Self.bundle)
        case .usageStatistics: LocalizedStringResource("Send usage statistics", bundle: Self.bundle)
        case .sentReports: LocalizedStringResource("Show Reports", bundle: Self.bundle)
        }
    }

    // Plural where people may type either form: a word is found by its beginning.
    public var keywords: [LocalizedStringResource] {
        switch self {
        case .menuBarExtra:
            [
                LocalizedStringResource("menu bar", bundle: Self.bundle),
                LocalizedStringResource("status", bundle: Self.bundle),
                LocalizedStringResource("extra", bundle: Self.bundle),
                LocalizedStringResource("Dock", bundle: Self.bundle),
            ]
        case .quitChoice:
            [
                LocalizedStringResource("quit", bundle: Self.bundle),
                LocalizedStringResource("Ask", bundle: Self.bundle),
                LocalizedStringResource("Suspend", bundle: Self.bundle),
                LocalizedStringResource("Shut Down", bundle: Self.bundle),
                LocalizedStringResource("log out", bundle: Self.bundle),
                LocalizedStringResource("restart", bundle: Self.bundle),
            ]
        case .backgroundService:
            [
                LocalizedStringResource("osmatesd", bundle: Self.bundle),
                LocalizedStringResource("service", bundle: Self.bundle),
                LocalizedStringResource("turn on", bundle: Self.bundle),
                LocalizedStringResource("turn off", bundle: Self.bundle),
                LocalizedStringResource("register", bundle: Self.bundle),
                LocalizedStringResource("unregister", bundle: Self.bundle),
                LocalizedStringResource("Login Items", bundle: Self.bundle),
                LocalizedStringResource("version", bundle: Self.bundle),
                LocalizedStringResource("process", bundle: Self.bundle),
            ]
        case .edition:
            [
                LocalizedStringResource("Free", bundle: Self.bundle),
                LocalizedStringResource("Pro", bundle: Self.bundle),
                LocalizedStringResource("Team", bundle: Self.bundle),
                LocalizedStringResource("license", bundle: Self.bundle),
            ]
        case .signIn:
            [
                LocalizedStringResource("sign in", bundle: Self.bundle),
                LocalizedStringResource("sign out", bundle: Self.bundle),
                LocalizedStringResource("email", bundle: Self.bundle),
                LocalizedStringResource("Macs", bundle: Self.bundle),
                LocalizedStringResource("This Mac", bundle: Self.bundle),
                LocalizedStringResource("Check Now", bundle: Self.bundle),
                LocalizedStringResource("activate", bundle: Self.bundle),
                LocalizedStringResource("offline", bundle: Self.bundle),
                LocalizedStringResource("manage", bundle: Self.bundle),
            ]
        case .coverage:
            [
                LocalizedStringResource("updates through", bundle: Self.bundle),
                LocalizedStringResource("renew", bundle: Self.bundle),
                LocalizedStringResource("renewed late", bundle: Self.bundle),
                LocalizedStringResource("confirmed through", bundle: Self.bundle),
            ]
        case .editionFeatures:
            [
                LocalizedStringResource("features", bundle: Self.bundle),
                LocalizedStringResource("plans", bundle: Self.bundle),
                LocalizedStringResource("License Agreement", bundle: Self.bundle),
            ]
        case .agentApps:
            [
                LocalizedStringResource("connect", bundle: Self.bundle),
                LocalizedStringResource("MCP", bundle: Self.bundle),
            ]
        case .commandLineLink:
            [
                LocalizedStringResource("command line", bundle: Self.bundle),
                LocalizedStringResource("CLI", bundle: Self.bundle),
                LocalizedStringResource("Terminal", bundle: Self.bundle),
                LocalizedStringResource("link", bundle: Self.bundle),
                LocalizedStringResource("Homebrew", bundle: Self.bundle),
            ]
        case .commandLinePath:
            [
                LocalizedStringResource("PATH", bundle: Self.bundle),
                LocalizedStringResource("shell", bundle: Self.bundle),
                LocalizedStringResource("zsh", bundle: Self.bundle),
                LocalizedStringResource("bash", bundle: Self.bundle),
                LocalizedStringResource("fish", bundle: Self.bundle),
            ]
        case .sshByName:
            [
                LocalizedStringResource("ssh", bundle: Self.bundle),
                LocalizedStringResource("scp", bundle: Self.bundle),
                LocalizedStringResource("config", bundle: Self.bundle),
                LocalizedStringResource("Include", bundle: Self.bundle),
                LocalizedStringResource("host names", bundle: Self.bundle),
            ]
        case .sshQualifiedNames:
            [
                LocalizedStringResource(".osmates", bundle: Self.bundle),
                LocalizedStringResource("host names", bundle: Self.bundle),
            ]
        case .remoteThisMac:
            [
                LocalizedStringResource("This Mac", bundle: Self.bundle),
                LocalizedStringResource("MCP", bundle: Self.bundle),
                LocalizedStringResource("HTTP", bundle: Self.bundle),
                LocalizedStringResource("URL", bundle: Self.bundle),
                LocalizedStringResource("localhost", bundle: Self.bundle),
                LocalizedStringResource("bearer", bundle: Self.bundle),
            ]
        case .remoteThisNetwork:
            [
                LocalizedStringResource("This Network", bundle: Self.bundle),
                LocalizedStringResource("VPN", bundle: Self.bundle),
                LocalizedStringResource("keys", bundle: Self.bundle),
                LocalizedStringResource("fingerprint", bundle: Self.bundle),
                LocalizedStringResource("device key", bundle: Self.bundle),
            ]
        case .pairedMacs:
            [
                LocalizedStringResource("pair", bundle: Self.bundle),
                LocalizedStringResource("unpair", bundle: Self.bundle),
                LocalizedStringResource("connect to a Mac", bundle: Self.bundle),
                LocalizedStringResource("codes", bundle: Self.bundle),
            ]
        case .tailnetBrowser:
            [
                LocalizedStringResource("Tailscale", bundle: Self.bundle),
                LocalizedStringResource("Tailnet Browser", bundle: Self.bundle),
                LocalizedStringResource("phones", bundle: Self.bundle),
                LocalizedStringResource("passkeys", bundle: Self.bundle),
                LocalizedStringResource("certificates", bundle: Self.bundle),
            ]
        case .cloudClients:
            [
                LocalizedStringResource("Funnel", bundle: Self.bundle),
                LocalizedStringResource("connectors", bundle: Self.bundle),
                LocalizedStringResource("web", bundle: Self.bundle),
                LocalizedStringResource("revoke", bundle: Self.bundle),
            ]
        case .remoteTokens:
            [
                LocalizedStringResource("new token", bundle: Self.bundle),
                LocalizedStringResource("revoke", bundle: Self.bundle),
                LocalizedStringResource("Authorization", bundle: Self.bundle),
            ]
        case .backUpMachines:
            [
                LocalizedStringResource("Backups", bundle: Self.bundle),
                LocalizedStringResource("exclude", bundle: Self.bundle),
            ]
        case .downloadedImages:
            [
                LocalizedStringResource("image cache", bundle: Self.bundle),
                LocalizedStringResource("IPSW", bundle: Self.bundle),
                LocalizedStringResource("ISO", bundle: Self.bundle),
                LocalizedStringResource("restore images", bundle: Self.bundle),
                LocalizedStringResource("installers", bundle: Self.bundle),
                LocalizedStringResource("folder", bundle: Self.bundle),
                LocalizedStringResource("location", bundle: Self.bundle),
                LocalizedStringResource("drives", bundle: Self.bundle),
            ]
        case .version:
            [
                LocalizedStringResource("update", bundle: Self.bundle),
                LocalizedStringResource("available", bundle: Self.bundle),
            ]
        case .automaticChecks:
            [LocalizedStringResource("automatic", bundle: Self.bundle)]
        case .automaticDownloads:
            [
                LocalizedStringResource("install", bundle: Self.bundle),
                LocalizedStringResource("downloads", bundle: Self.bundle),
            ]
        case .betaVersions:
            [
                LocalizedStringResource("betas", bundle: Self.bundle),
                LocalizedStringResource("prerelease", bundle: Self.bundle),
                LocalizedStringResource("channel", bundle: Self.bundle),
            ]
        case .newerRelease:
            [
                LocalizedStringResource("install anyway", bundle: Self.bundle),
                LocalizedStringResource("renewal", bundle: Self.bundle),
            ]
        case .checkNow:
            [
                LocalizedStringResource("last checked", bundle: Self.bundle),
                LocalizedStringResource("check for updates", bundle: Self.bundle),
            ]
        case .crashReports:
            [
                LocalizedStringResource("crashes", bundle: Self.bundle),
                LocalizedStringResource("hangs", bundle: Self.bundle),
                LocalizedStringResource("reports", bundle: Self.bundle),
            ]
        case .usageStatistics:
            [LocalizedStringResource("analytics", bundle: Self.bundle)]
        case .sentReports:
            [
                LocalizedStringResource("sent", bundle: Self.bundle),
                LocalizedStringResource("waiting", bundle: Self.bundle),
                LocalizedStringResource("Privacy Policy", bundle: Self.bundle),
            ]
        }
    }

    private static var bundle: LocalizedStringResource.BundleDescription {
        .atURL(Bundle.module.bundleURL)
    }
}

extension View {
    public func settingsItem(_ item: SettingsItem) -> some View {
        settingsEntry(item)
    }

    public func settingsItem(member item: SettingsItem) -> some View {
        settingsEntry(member: item)
    }
}
