import Foundation
import OSMatesDomain
import Virtualization
import os

// A Linux machine's variable store made to match its Secure Boot setting at a cold start, through the framework's
// calls with its default keys; OSMates holds no key (ADR-0167). A store that matches is not written. The calls are
// macOS 27's (ADR-0221).
enum SecureBootStore {
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "virtualization")

    // On: the store is made when there is none, the default keys enrolled while db is empty, and Secure Boot turned
    // on with the default platform key; a failure fails the start. Off: Secure Boot is turned off with the keys and the
    // guest's dbx updates kept; a failure is logged, and the firmware decides. Without the calls, on fails the start
    // before the store is touched, and off leaves the store as the firmware has it.
    static func apply(_ on: Bool, at url: URL, macOS: HostMacOS) throws {
        guard macOS.has(.linuxSecureBootOnVirtualization), #available(macOS 27.0, *) else {
            if on { throw VirtualizationError.secureBootNeedsMacOS }
            logger.notice(
                "The variable store \(url.path, privacy: .public) keeps the firmware's Secure Boot setting: \(HostMacOS.needs(.linuxSecureBootOnVirtualization), privacy: .public) is needed to read it"
            )
            return
        }
        try applyOnMacOS27(on, at: url)
    }

    @available(macOS 27.0, *)
    private static func applyOnMacOS27(_ on: Bool, at url: URL) throws {
        if on {
            do {
                let store =
                    FileManager.default.fileExists(atPath: url.path)
                    ? VZEFIVariableStore(url: url) : try VZEFIVariableStore(creatingVariableStoreAt: url)
                // Each start of a machine with Secure Boot on reads only this.
                guard try !store.isSecureBootEnabled else { return }
                if try store.enrolledSecureBootSignatures.dbSignatures.allSatisfy({ $0.signatures.isEmpty }) {
                    try store.enrollDefaultSecureBootSignatures()
                }
                try store.enableSecureBootUsingDefaultPlatformKey()
            } catch {
                throw VirtualizationError.secureBootUnavailable(url.path, error.frameworkReason)
            }
            return
        }
        // A new store starts with Secure Boot off.
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let store = VZEFIVariableStore(url: url)
            if try store.isSecureBootEnabled {
                try store.disableSecureBoot()
            }
        } catch {
            logger.error(
                "The variable store \(url.path, privacy: .public) did not turn Secure Boot off: \(error.frameworkReason, privacy: .public)"
            )
        }
    }
}
