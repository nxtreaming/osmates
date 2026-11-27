import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// Settings > Account over osmatesd, which decides the edition and alone holds the account's tokens (ADR-0164).
@MainActor
@Observable
public final class AccountModel {
    public enum Reading: Equatable, Sendable {
        case reading
        case read(Entitlement)
        // The first read failed; a later failure keeps what was read.
        case failed(String)
    }

    // A step the pane took that failed, which it words as a RecoverableFailure (ADR-0104).
    public struct Failure: Identifiable, Sendable {
        public enum Action: Hashable, Sendable {
            case signIn, signOut, removeMac, refresh, importFile
        }

        public let id = UUID()
        public var action: Action
        public var error: any Error
    }

    public private(set) var reading = Reading.reading
    // Nil until osmatesd first answers; a later failure keeps what was read.
    public private(set) var status: AccountStatus?
    // The Macs… sheet's list, nil until it is read.
    public private(set) var macs: [AccountMac]?
    public private(set) var macsProblem: (any Error)?
    // From osmatesd's begin to its answer to the browser's address.
    public private(set) var isSigningIn = false
    // A sign-out, removal, refresh or import waits for osmatesd.
    public private(set) var isBusy = false
    public var failure: Failure?

    @ObservationIgnored private let source: any EditionSource
    @ObservationIgnored private let account: any AccountService
    @ObservationIgnored private let web: any WebAuthentication
    @ObservationIgnored private let updater: SoftwareUpdater?
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var signInTask: Task<Void, Never>?

    // `updater` takes the year of updates Sparkle's offers follow, and reads through this model while it has none.
    public init(
        source: any EditionSource, account: any AccountService, web: any WebAuthentication,
        updater: SoftwareUpdater? = nil, now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.source = source
        self.account = account
        self.web = web
        self.updater = updater
        self.now = now
        updater?.readsEdition = { [weak self] in await self?.refresh() }
    }

    // A build without the account, as the panes that only read the edition need it.
    public convenience init(source: any EditionSource, updater: SoftwareUpdater? = nil) {
        self.init(source: source, account: UnavailableAccount(), web: NoBrowser(), updater: updater)
    }

    public var entitlement: Entitlement? {
        guard case .read(let entitlement) = reading else { return nil }
        return entitlement
    }

    public var isSignedIn: Bool { status?.availability == .signedIn }

    public var offersSignIn: Bool { status?.availability == .signedOut }

    // While a Mac's activation file holds, the account can't remove it.
    public func heldOffline(_ mac: AccountMac) -> Date? {
        mac.offlineUntil.flatMap { $0 > now() ? $0 : nil }
    }

    public var thisMacOfflineUntil: Date? {
        status?.thisMac.flatMap(heldOffline)
    }

    // Signed out, only an activation file gives this Mac Pro or Team.
    public var activatedUntil: Date? {
        guard offersSignIn, let entitlement, entitlement.edition != .free else { return nil }
        return thisMacOfflineUntil ?? entitlement.validThrough
    }

    public var canRemoveThisMacOnSignOut: Bool {
        isSignedIn && status?.thisMac != nil && thisMacOfflineUntil == nil
    }

    public func canRemove(_ mac: AccountMac) -> Bool {
        mac.isThisMac ? canRemoveThisMacOnSignOut : heldOffline(mac) == nil
    }

    // Memory and disk only: neither read reaches the account service.
    public func refresh() async {
        await readEdition()
        await readStatus()
    }

    // One sign-in at a time: a second request, as a link's, waits for the open one.
    public func signIn() async {
        if let open = signInTask {
            await open.value
            return
        }
        let task = Task { await signInThroughTheBrowser() }
        signInTask = task
        await task.value
        signInTask = nil
        await refresh()
    }

    // Closes the page; an address the browser already gave is osmatesd's to redeem.
    public func cancelSignIn() {
        signInTask?.cancel()
    }

    public func signOut(removingThisMac: Bool) async {
        guard isSignedIn else { return }
        if removingThisMac, let mac = status?.thisMac, let until = thisMacOfflineUntil {
            failure = Failure(action: .signOut, error: ServiceError.accountMacHeldOffline(name: mac.name, until: until))
            return
        }
        await perform(.signOut) {
            status = try await account.signOut(removingThisMac: removingThisMac)
            macs = nil
        }
        await readEdition()
    }

    // This Mac first, then the most recently seen.
    public func readMacs() async {
        do {
            macs = try await account.macs().sorted(by: Self.listed)
            macsProblem = nil
        } catch {
            macsProblem = error
        }
    }

    // Removing this Mac frees its place and ends its sign-in, so it signs out with it.
    public func remove(_ mac: AccountMac) async {
        if mac.isThisMac {
            await signOut(removingThisMac: true)
            return
        }
        if let until = heldOffline(mac) {
            failure = Failure(
                action: .removeMac, error: ServiceError.accountMacHeldOffline(name: mac.name, until: until))
            return
        }
        let placeless = holdsNoPlace
        var removed = false
        await perform(.removeMac) {
            try await account.removeMac(mac.id)
            removed = true
        }
        guard removed else { return }
        // This Mac takes the place just freed only when it next asks the account.
        if placeless {
            await refreshAccount()
        } else {
            await readStatus()
            await readEdition()
        }
        await readMacs()
    }

    // Asks the account service now, rather than at osmatesd's next daily refresh.
    public func refreshAccount() async {
        await perform(.refresh) {
            status = try await account.refresh()
        }
        await readEdition()
    }

    // True once osmatesd took the file, so its sheet can close.
    @discardableResult
    public func importFile(at file: URL) async -> Bool {
        var imported = false
        await perform(.importFile) {
            status = try await account.importFile(try Self.contents(of: file))
            macs = nil
            imported = true
        }
        await readEdition()
        return imported
    }

    // A control that turns `feature` on: disabled while the edition leaves it out. One already on stays enabled, so it
    // can always be turned off, and an edition not read yet disables nothing, as osmatesd's gate still decides.
    public func requirement(for feature: EditionFeature, isOn: Bool) -> EditionRequirement? {
        guard !isOn, let entitlement, !entitlement.allows(feature, .add) else { return nil }
        return EditionRequirement(feature: feature, entitlement: entitlement)
    }

    // The features no control may turn on now; none before the first read.
    public var leftOut: Set<EditionFeature> {
        Set(EditionFeature.allCases.filter { requirement(for: $0, isOn: false) != nil })
    }

    // What Pro adds, more machines first, each with whether this Mac has it.
    public var features: [(feature: EditionFeature, isIncluded: Bool)] {
        EditionFeature.allCases.map { (feature: $0, isIncluded: entitlement?.features.contains($0) ?? false) }
    }

    private func readEdition() async {
        do {
            let entitlement = try await source.entitlement()
            reading = .read(entitlement)
            updater?.cover(entitlement)
        } catch {
            if entitlement == nil {
                reading = .failed((error as? any LocalizedError)?.errorDescription ?? String(describing: error))
            }
        }
    }

    private var holdsNoPlace: Bool {
        if case .macLimit? = entitlement?.lapse { return true }
        return isSignedIn && status?.thisMac == nil
    }

    private func readStatus() async {
        if let status = try? await account.accountStatus() {
            self.status = status
        }
    }

    // The app opens osmatesd's page and hands back the address it answered on; osmatesd checks and redeems it.
    private func signInThroughTheBrowser() async {
        if status == nil {
            await readStatus()
        }
        // A status osmatesd didn't answer still asks, so the begin's failure says why.
        guard status?.availability != .signedIn, status?.availability != .notInThisBuild else { return }
        isSigningIn = true
        defer { isSigningIn = false }
        failure = nil
        let begun: AccountBrowserSignIn
        do {
            begun = try await account.beginBrowserSignIn()
        } catch {
            report(.signIn, error)
            return
        }
        let callback: URL
        do {
            callback = try await web.authenticate(at: begun.authorizationURL, callbackScheme: begun.callbackScheme)
        } catch {
            // A task of its own, so a cancelled sign-in still ends osmatesd's flow rather than its 10 minutes.
            let account = account
            await Task { try? await account.cancelSignIn(begun.flow) }.value
            report(.signIn, error)
            return
        }
        do {
            status = try await account.finishBrowserSignIn(begun.flow, callback: callback)
            macs = nil
        } catch {
            report(.signIn, error)
        }
    }

    private func perform(_ action: Failure.Action, _ step: () async throws -> Void) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        failure = nil
        do {
            try await step()
        } catch {
            report(action, error)
        }
    }

    // The person closing the page is no failure.
    private func report(_ action: Failure.Action, _ error: any Error) {
        switch error {
        case WebAuthenticationError.cancelled, ServiceError.accountSignInFailed(.cancelled), is CancellationError:
            return
        default:
            failure = Failure(action: action, error: error)
        }
    }

    private static func listed(_ first: AccountMac, _ second: AccountMac) -> Bool {
        if first.isThisMac != second.isThisMac {
            return first.isThisMac
        }
        if first.lastSeen != second.lastSeen {
            return (first.lastSeen ?? .distantPast) > (second.lastSeen ?? .distantPast)
        }
        return first.name.localizedStandardCompare(second.name) == .orderedAscending
    }

    // Read no further than the official client takes, so a large file is refused unread.
    private static func contents(of file: URL) throws -> Data {
        let accessing = file.startAccessingSecurityScopedResource()
        defer {
            if accessing { file.stopAccessingSecurityScopedResource() }
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: AccountFile.maximumSize + 1) ?? Data()
        guard data.count <= AccountFile.maximumSize else { throw ServiceError.accountFileRefused(.notOSMates) }
        return data
    }
}

// A build without the account opens no page: UnavailableAccount refuses the sign-in before one would.
private struct NoBrowser: WebAuthentication {
    func authenticate(at url: URL, callbackScheme: String) async throws -> URL {
        throw WebAuthenticationError.failed("this copy of OSMates has no account sign-in")
    }
}

// Why a control is off, with what a refusal of osmatesd offers: See Plans and Account Settings, the account first on a
// Mac whose Pro or Team lapsed (ADR-0164 point 13).
public struct EditionRequirement: Equatable, Sendable {
    public var feature: EditionFeature
    public var actions: [RecoveryAction]

    public init(feature: EditionFeature, entitlement: Entitlement) {
        self.feature = feature
        actions = ServiceError.editionActions(entitlement)
    }
}
