import Foundation
import OSMatesDomain
import OSMatesPresentation

enum RemoteWords {
    static func failure(_ action: RemoteSettingsModel.Failure.Action) -> String {
        switch action {
        case .local: String(localized: "MCP over HTTP couldn’t change.", bundle: .module)
        case .create: String(localized: "The token couldn’t be made.", bundle: .module)
        case .revoke: String(localized: "The token couldn’t be revoked.", bundle: .module)
        case .network: String(localized: "This Network couldn’t change.", bundle: .module)
        case .unpair: String(localized: "The Mac couldn’t be unpaired.", bundle: .module)
        case .allowKey: String(localized: "The device key couldn’t be read.", bundle: .module)
        case .newKey: String(localized: "The new device key couldn’t be made.", bundle: .module)
        }
    }

    static func keyAdvice(_ problem: DeviceKeyProblem) -> String {
        switch problem {
        case .needsPermission:
            String(
                localized:
                    "After an update, the keychain asks before OSMates uses this Mac’s key. Choose Allow…, then Always Allow in the keychain’s dialog: your paired Macs stay paired.",
                bundle: .module)
        case .denied:
            String(
                localized:
                    "The keychain was told not to give this Mac’s key to OSMates. Choose Allow… to be asked again, or make a new key, which every paired Mac pairs with again.",
                bundle: .module)
        case .missing:
            String(
                localized:
                    "This Mac’s key is gone from the login keychain. A new key works once every paired Mac pairs again.",
                bundle: .module)
        case .unreadable:
            String(
                localized:
                    "The login keychain doesn’t read this Mac’s key. A new key works once every paired Mac pairs again.",
                bundle: .module)
        }
    }

    @MainActor
    static func networkState(of model: RemoteSettingsModel) -> String {
        if model.isNetworkListening {
            // A port is not a quantity: an integer here would take the locale's grouping, as 7.331.
            return String(localized: "Listening on port \(String(DeviceProtocol.port))", bundle: .module)
        }
        if model.keyProblem != nil {
            return String(localized: "Waiting for this Mac’s key", bundle: .module)
        }
        if let problem = model.networkProblem {
            return String(localized: "Can’t listen: \(problem)", bundle: .module)
        }
        return String(localized: "Starting", bundle: .module)
    }

    // One fact a line: the tools, until when, and its sessions now or when it was last used.
    static func token(_ token: RemoteToken, sessions: Int) -> String {
        var lines = [String(localized: "\(token.profile.title) tools", bundle: .module)]
        if let expires = token.expiresAt {
            lines.append(
                String(
                    localized: "Expires \(expires.formatted(date: .abbreviated, time: .shortened))", bundle: .module))
        }
        if sessions > 0 {
            lines.append(
                String(
                    AttributedString(
                        localized: "^[\(sessions) session](inflect: true) now", bundle: .module
                    ).characters))
        } else if let used = token.lastUsedAt {
            lines.append(
                String(localized: "Last used \(used.formatted(.relative(presentation: .named)))", bundle: .module))
        }
        return lines.joined(separator: "\n")
    }

    // A row's button as VoiceOver names it, with what it acts on, since every row has one.
    static func revoke(_ token: RemoteToken) -> String {
        String(localized: "Revoke “\(token.name)”…", bundle: .module)
    }

    static func unpair(_ name: String) -> String {
        String(localized: "Unpair “\(name)”…", bundle: .module)
    }

    static func paired(_ mac: PairedMac) -> String {
        String(localized: "Connects to this Mac", bundle: .module) + "\n" + key(mac.fingerprint)
    }

    static func reached(_ mac: RemoteMac) -> String {
        String(localized: "This Mac connects to it at \(mac.address)", bundle: .module) + "\n" + key(mac.fingerprint)
    }

    static func key(_ fingerprint: DeviceFingerprint) -> String {
        String(localized: "Key \(fingerprint.short)", bundle: .module)
    }
}
