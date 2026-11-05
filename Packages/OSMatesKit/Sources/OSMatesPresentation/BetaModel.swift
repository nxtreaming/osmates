import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// Settings > Updates' and the welcome's connection to osmates.com, on a beta build only (ADR-0154).
@MainActor
@Observable
public final class BetaModel {
    public enum Status: Hashable, Sendable {
        case checking
        case notConnected
        case connected(BetaMembership)
        case ended
        case unchecked
    }

    public private(set) var status = Status.checking
    // A link or an unlink is under way.
    public private(set) var isBusy = false
    // The last link's failure, never a cancel.
    public private(set) var failure: BetaLinkFailure?
    // A link or an unlink may end while /beta/api/me is asked: then that answer is about a token gone.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private let account: BetaAccount
    @ObservationIgnored private let updater: SoftwareUpdater

    public init(account: BetaAccount, updater: SoftwareUpdater) {
        self.account = account
        self.updater = updater
    }

    public func refresh() async {
        guard !isBusy else { return }
        generation += 1
        let asked = generation
        let connection = await account.connection()
        guard asked == generation else { return }
        status = Status(connection)
        follow()
    }

    // The site links only a tester with access, so a link's name is a connected tester's.
    public func connect() async {
        guard !isBusy else { return }
        isBusy = true
        generation += 1
        failure = nil
        do {
            let name = try await account.link()
            status = .connected(BetaMembership(name: name, access: .active))
        } catch BetaLinkFailure.cancelled {
            // The person closed the page.
        } catch let error as BetaLinkFailure {
            failure = error
        } catch {
            failure = .unreachable(String(describing: error))
        }
        isBusy = false
        follow()
    }

    public func disconnect() async {
        guard !isBusy else { return }
        isBusy = true
        generation += 1
        failure = nil
        do {
            try await account.unlink()
            status = .notConnected
            updater.carry(betaToken: nil)
        } catch {
            failure = .keychain(String(describing: error))
            follow()
        }
        isBusy = false
    }

    private func follow() {
        guard case .success(let token) = Result(catching: { try account.storedToken() }) else { return }
        updater.carry(betaToken: token)
    }
}

extension BetaModel.Status {
    init(_ connection: BetaConnection) {
        self =
            switch connection {
            case .notConnected: .notConnected
            case .connected(let membership): .connected(membership)
            case .ended: .ended
            case .unchecked: .unchecked
            }
    }
}
