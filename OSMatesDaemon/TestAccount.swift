#if DEBUG
    import Foundation
    import OSMatesApplication
    import OSMatesDomain

    // The account from the JSON AccountStatus the TestAccount default names; release.sh refuses a build with it.
    struct TestAccount: AccountService {
        static let defaultKey = "TestAccount"

        let file: URL

        static func named() -> TestAccount? {
            UserDefaults.standard.string(forKey: defaultKey).map { TestAccount(file: URL(filePath: $0)) }
        }

        func accountStatus() throws -> AccountStatus {
            try JSONDecoder().decode(AccountStatus.self, from: Data(contentsOf: file))
        }

        func beginBrowserSignIn() throws -> AccountBrowserSignIn {
            throw ServiceError.accountSignInFailed(.unreachable)
        }

        func finishBrowserSignIn(_ flow: AccountFlowID, callback: URL) throws -> AccountStatus {
            throw ServiceError.accountSignInFailed(.notOpen)
        }

        func beginDeviceCode() throws -> AccountDeviceCode {
            throw ServiceError.accountSignInFailed(.unreachable)
        }

        func deviceCodeOutcome(_ flow: AccountFlowID, waitingUpTo: Duration) throws -> AccountDeviceCodeOutcome {
            throw ServiceError.accountSignInFailed(.notOpen)
        }

        func cancelSignIn(_ flow: AccountFlowID) {}

        // Written back, so a test sees the pane signed out after it.
        func signOut(removingThisMac: Bool) throws -> AccountStatus {
            let status = AccountStatus(availability: .signedOut, machineID: try accountStatus().machineID)
            try JSONEncoder().encode(status).write(to: file, options: .atomic)
            return status
        }

        func macs() throws -> [AccountMac] {
            let status = try signedIn()
            return status.thisMac.map { [$0] } ?? []
        }

        func removeMac(_ id: AccountMacID) throws {
            let status = try signedIn()
            guard let mac = status.thisMac, mac.id == id else {
                throw ServiceError.invalidInput("The account has no Mac \(id).")
            }
            if let until = mac.offlineUntil, until > .now {
                throw ServiceError.accountMacHeldOffline(name: mac.name, until: until)
            }
            _ = try signOut(removingThisMac: true)
        }

        func refresh() throws -> AccountStatus {
            try signedIn()
        }

        func importFile(_ file: Data) throws -> AccountStatus {
            throw ServiceError.accountFileRefused(.damaged)
        }

        private func signedIn() throws -> AccountStatus {
            let status = try accountStatus()
            guard status.availability == .signedIn else { throw ServiceError.accountSignInRequired }
            return status
        }
    }
#endif
