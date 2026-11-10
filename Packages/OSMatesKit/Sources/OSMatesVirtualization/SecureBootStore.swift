import Foundation
import OSMatesDomain
import Virtualization
import os

// A Linux machine's variable store made to match its Secure Boot setting at a cold start, through the framework's
// calls with its default keys; OSMates holds no key (ADR-0167). A store that matches is not written.
enum SecureBootStore {
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "virtualization")

    // On: the store is made when there is none, the default keys enrolled while db is empty, and Secure Boot turned
    // on with the default platform key; a failure fails the start. Off: Secure Boot is turned off with the keys and the
    // guest's dbx updates kept; a failure is logged, and the firmware decides.
    static func apply(_ on: Bool, at url: URL) throws {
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
                throw VirtualizationError.secureBootUnavailable(url.path, Self.reason(error))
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
                "The variable store \(url.path, privacy: .public) did not turn Secure Boot off: \(Self.reason(error), privacy: .public)"
            )
        }
    }

    private static func reason(_ error: any Error) -> String {
        let error = error as NSError
        return (error.userInfo[NSLocalizedFailureReasonErrorKey] as? String) ?? error.localizedDescription
    }
}
