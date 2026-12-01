import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

public final class FakeAccountService: OfficialAccount {
    public enum Request: Hashable, Sendable, CaseIterable {
        case entitlement, status, beginBrowserSignIn, finishBrowserSignIn, beginDeviceCode, deviceCodeOutcome, macs
        case removeMac, refresh, importFile
    }

    public enum Call: Hashable, Sendable {
        case beginBrowserSignIn
        case finishBrowserSignIn(AccountFlowID, callback: URL)
        case beginDeviceCode
        case cancelSignIn(AccountFlowID)
        case signOut(removingThisMac: Bool)
        case macs
        case removeMac(AccountMacID)
        case refresh
        case importFile(Data)
    }

    private struct State {
        var status: AccountStatus
        var entitlement: Entitlement
        var signsInAs: AccountStatus
        var signedInEntitlement: Entitlement
        var macs: [AccountMac]
        var failures: [Request: any Error & Sendable] = [:]
        var revokeFails = false
        var browserFlows: Set<AccountFlowID> = []
        var deviceFlows: [AccountFlowID: AccountDeviceCodeOutcome] = [:]
        var deviceCodes: [AccountFlowID] = []
        var whileBeginning: (@Sendable () -> Void)?
        var forgetsCancelledFlows = false
        var refreshed: (status: AccountStatus, entitlement: Entitlement)?
        var calls: [Call] = []
    }

    public static let thisMac = AccountMac(
        id: sampleID("dev_01jbvh7pn9e3sv4bzq4rqk4kzh"), name: "Build Mac",
        lastSeen: Date(timeIntervalSince1970: 1_800_000_000), licensedSince: Date(timeIntervalSince1970: 1_790_000_000),
        isThisMac: true)
    public static let otherMac = AccountMac(
        id: sampleID("dev_01jbvh7pn9e3sv4bzq4rqk4m00"), name: "Studio",
        lastSeen: Date(timeIntervalSince1970: 1_799_000_000), licensedSince: Date(timeIntervalSince1970: 1_791_000_000))
    public static let signedOut = AccountStatus(
        availability: .signedOut, machineID: FakeHostIdentity.sampleID, manageURL: page(""))
    public static let accountID = AccountID("acct_01jbvh7pn9e3sv4bzq4rqk4kzh")
    public static let signedIn = AccountStatus(
        availability: .signedIn, accountID: accountID, email: "ada@example.com", thisMac: thisMac, macsInUse: 2,
        macLimit: 3, machineID: FakeHostIdentity.sampleID, lastConfirmed: Date(timeIntervalSince1970: 1_800_000_000),
        manageURL: page(""))
    // The account host's claimed address, as the official app's sign-in answers at.
    public static let callback = BrowserCallback.https(
        host: "account.example.com", path: "/oauth/callback/osmates-macos")

    private let state: Mutex<State>
    private let changed: AsyncStream<Void>.Continuation
    public let changes: AsyncStream<Void>

    public init(
        status: AccountStatus = FakeAccountService.signedOut, entitlement: Entitlement = .free(.account),
        signsInAs: AccountStatus = FakeAccountService.signedIn, signedInEntitlement: Entitlement = .pro(),
        macs: [AccountMac] = [FakeAccountService.thisMac, FakeAccountService.otherMac]
    ) {
        state = Mutex(
            State(
                status: status, entitlement: entitlement, signsInAs: signsInAs,
                signedInEntitlement: signedInEntitlement, macs: macs))
        (changes, changed) = AsyncStream.makeStream(of: Void.self)
    }

    deinit {
        changed.finish()
    }

    public var calls: [Call] {
        state.withLock { $0.calls }
    }

    public var accountMacs: [AccountMac] {
        state.withLock { $0.macs }
    }

    // The flows of the codes begun, oldest first, for a test to settle as the person at the page would.
    public var deviceCodes: [AccountFlowID] {
        state.withLock { $0.deviceCodes }
    }

    // Runs inside the next code's begin, before its caller has the flow.
    public func whileBeginningDeviceCode(_ body: @escaping @Sendable () -> Void) {
        state.withLock { $0.whileBeginning = body }
    }

    // As osmatesd may, a cancel drops the code's flow, so a wait for it answers notOpen.
    public func forgetCancelledFlows() {
        state.withLock { $0.forgetsCancelledFlows = true }
    }

    // A change of the entitlement yields on `changes`, as the official account's refresh does.
    public func set(_ status: AccountStatus, entitlement: Entitlement? = nil) {
        state.withLock { state in
            state.status = status
            if let entitlement {
                state.entitlement = entitlement
            }
        }
        if entitlement != nil {
            changed.yield()
        }
    }

    // What the account service answers at the next refresh, as when a freed place gives this Mac its plan.
    public func refreshes(to status: AccountStatus, entitlement: Entitlement) {
        state.withLock { $0.refreshed = (status, entitlement) }
    }

    public func fail(_ request: Request, with error: any Error & Sendable) {
        state.withLock { $0.failures[request] = error }
    }

    public func succeed(_ request: Request) {
        state.withLock { $0.failures[request] = nil }
    }

    // Sign-outs from now on can't tell the account service, and say so in their status.
    public func failRevokes() {
        state.withLock { $0.revokeFails = true }
    }

    // What the person did at the page with the code: a sign-in, a refusal, or the code running out.
    public func settle(_ flow: AccountFlowID, as outcome: AccountDeviceCodeOutcome) {
        let signedIn = state.withLock { state -> Bool in
            guard state.deviceFlows[flow] != nil else { return false }
            state.deviceFlows[flow] = outcome
            guard case .signedIn(let status) = outcome else { return false }
            state.status = status
            state.entitlement = state.signedInEntitlement
            return true
        }
        if signedIn {
            changed.yield()
        }
    }

    public func entitlement() async throws -> Entitlement {
        try state.withLock { state in
            if let failure = state.failures[.entitlement] { throw failure }
            return state.entitlement
        }
    }

    public func accountStatus() async throws -> AccountStatus {
        try state.withLock { state in
            if let failure = state.failures[.status] { throw failure }
            return state.status
        }
    }

    public func beginBrowserSignIn() async throws -> AccountBrowserSignIn {
        let flow = AccountFlowID()
        try call(.beginBrowserSignIn, .beginBrowserSignIn) { _ = $0.browserFlows.insert(flow) }
        return AccountBrowserSignIn(
            flow: flow, authorizationURL: Self.page("oauth/authorize?state=\(flow)"), callback: Self.callback)
    }

    public func finishBrowserSignIn(_ flow: AccountFlowID, callback: URL) async throws -> AccountStatus {
        let status = try call(.finishBrowserSignIn(flow, callback: callback), .finishBrowserSignIn) { state in
            guard state.browserFlows.remove(flow) != nil else { throw ServiceError.accountSignInFailed(.notOpen) }
            state.status = state.signsInAs
            state.entitlement = state.signedInEntitlement
            return state.status
        }
        changed.yield()
        return status
    }

    public func beginDeviceCode() async throws -> AccountDeviceCode {
        let flow = AccountFlowID()
        let whileBeginning = try call(.beginDeviceCode, .beginDeviceCode) { state in
            state.deviceFlows[flow] = .waiting
            state.deviceCodes.append(flow)
            defer { state.whileBeginning = nil }
            return state.whileBeginning
        }
        whileBeginning?()
        return AccountDeviceCode(
            flow: flow, userCode: "BCDF-GHJK", verificationURI: Self.page("device"),
            expiresAt: Date.now.addingTimeInterval(600))
    }

    // Until the test settles the flow or the wait ends.
    public func deviceCodeOutcome(_ flow: AccountFlowID, waitingUpTo wait: Duration) async throws
        -> AccountDeviceCodeOutcome
    {
        let clock = ContinuousClock()
        let deadline = clock.now + wait
        while true {
            let outcome = try state.withLock { state in
                if let failure = state.failures[.deviceCodeOutcome] { throw failure }
                guard let outcome = state.deviceFlows[flow] else { throw ServiceError.accountSignInFailed(.notOpen) }
                return outcome
            }
            guard outcome == .waiting, clock.now < deadline else { return outcome }
            try await Task.sleep(for: min(.milliseconds(10), deadline - clock.now))
        }
    }

    public func cancelSignIn(_ flow: AccountFlowID) async {
        state.withLock { state in
            state.calls.append(.cancelSignIn(flow))
            state.browserFlows.remove(flow)
            if state.forgetsCancelledFlows {
                state.deviceFlows[flow] = nil
            } else if state.deviceFlows[flow] == .waiting {
                state.deviceFlows[flow] = .failed(.cancelled)
            }
        }
    }

    public func signOut(removingThisMac: Bool) async -> AccountStatus {
        let status = state.withLock { state in
            state.calls.append(.signOut(removingThisMac: removingThisMac))
            if removingThisMac {
                state.macs.removeAll(where: \.isThisMac)
            }
            state.status = AccountStatus(
                availability: .signedOut, machineID: state.status.machineID,
                problem: state.revokeFails ? .revokeFailed : nil)
            state.entitlement = .free(.account)
            return state.status
        }
        changed.yield()
        return status
    }

    public func macs() async throws -> [AccountMac] {
        try call(.macs, .macs) { state in
            guard state.status.availability == .signedIn else { throw ServiceError.accountSignInRequired }
            return state.macs
        }
    }

    public func removeMac(_ id: AccountMacID) async throws {
        try call(.removeMac(id), .removeMac) { state in
            guard state.status.availability == .signedIn else { throw ServiceError.accountSignInRequired }
            guard let mac = state.macs.first(where: { $0.id == id }) else {
                throw ServiceError.invalidInput("The account has no Mac \(id).")
            }
            if let until = mac.offlineUntil {
                throw ServiceError.accountMacHeldOffline(name: mac.name, until: until)
            }
            state.macs.removeAll { $0.id == id }
        }
    }

    public func refresh() async throws -> AccountStatus {
        let (status, answered) = try call(.refresh, .refresh) { state in
            guard state.status.availability == .signedIn else { throw ServiceError.accountSignInRequired }
            guard let refreshed = state.refreshed else { return (state.status, false) }
            state.status = refreshed.status
            state.entitlement = refreshed.entitlement
            state.refreshed = nil
            return (state.status, true)
        }
        if answered {
            changed.yield()
        }
        return status
    }

    // The file signs this Mac in as `signsInAs`.
    public func importFile(_ file: Data) async throws -> AccountStatus {
        let status = try call(.importFile(file), .importFile) { state in
            state.status = state.signsInAs
            state.entitlement = state.signedInEntitlement
            return state.status
        }
        changed.yield()
        return status
    }

    private static func sampleID(_ text: String) -> AccountMacID {
        guard let id = AccountMacID(text) else { preconditionFailure("\(text) is a sample Mac ID.") }
        return id
    }

    private static func page(_ path: String) -> URL {
        URL(string: "https://account.example.com/\(path)") ?? URL(filePath: "/")
    }

    private func call<Value>(_ call: Call, _ request: Request, _ body: (inout State) throws -> Value) throws -> Value {
        try state.withLock { state in
            state.calls.append(call)
            if let failure = state.failures[request] { throw failure }
            return try body(&state)
        }
    }
}
