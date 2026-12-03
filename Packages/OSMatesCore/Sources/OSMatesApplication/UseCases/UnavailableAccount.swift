import Foundation
import OSMatesDomain

// The account of a build without the official app's private package: there is none, and nothing is sent.
public struct UnavailableAccount: AccountService {
    public init() {}

    public func accountStatus() -> AccountStatus {
        .notInThisBuild
    }

    public func beginBrowserSignIn() throws -> AccountBrowserSignIn {
        throw ServiceError.accountUnavailable
    }

    public func finishBrowserSignIn(_ flow: AccountFlowID, callback: URL) throws -> AccountStatus {
        throw ServiceError.accountUnavailable
    }

    public func beginDeviceCode() throws -> AccountDeviceCode {
        throw ServiceError.accountUnavailable
    }

    public func deviceCodeOutcome(_ flow: AccountFlowID, waitingUpTo: Duration) throws -> AccountDeviceCodeOutcome {
        throw ServiceError.accountUnavailable
    }

    public func cancelSignIn(_ flow: AccountFlowID) {}

    public func signOut(removingThisMac: Bool) -> AccountStatus {
        .notInThisBuild
    }

    public func macs() throws -> [AccountMac] {
        throw ServiceError.accountUnavailable
    }

    public func removeMac(_ id: AccountMacID) throws {
        throw ServiceError.accountUnavailable
    }

    public func refresh() throws -> AccountStatus {
        throw ServiceError.accountUnavailable
    }

    public func importFile(_ file: Data) throws -> AccountStatus {
        throw ServiceError.accountUnavailable
    }
}
