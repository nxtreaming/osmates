import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import Synchronization

// What the account's commands print with --json: this Mac's account, the edition osmatesd decided with it, and the
// report to the team the organization names, when it names one (ADR-0239).
public struct AccountOverview: Codable, Hashable, Sendable {
    public var account: AccountStatus
    public var entitlement: Entitlement
    public var team: TeamMacReportView?

    public init(account: AccountStatus, entitlement: Entitlement, team: TeamMacReportView? = nil) {
        self.account = account
        self.entitlement = entitlement
        self.team = team
    }
}

// What the TablePro Account makes an activation file for.
public struct AccountMachineID: Codable, Hashable, Sendable {
    public var machineID: String

    public init(machineID: String) {
        self.machineID = machineID
    }
}

// The app's sign-in needs the Mac's screen; elsewhere a code entered in any browser signs in (RFC 8628).
public enum AccountSignInRoute: Hashable, Sendable {
    case app
    case deviceCode

    // `onConsole`: this process's GUI session has the Mac's screen, which no SSH session has.
    public static func choose(device: Bool, environment: [String: String], onConsole: Bool) -> AccountSignInRoute {
        let overSSH = !(environment["SSH_CONNECTION"] ?? "").isEmpty
        return device || overSSH || !onConsole ? .deviceCode : .app
    }
}

// Control-C during a sign-in: osmatesd's flow ends through cancelSignIn, also when pressed before osmatesd named it.
public final class AccountSignInInterrupt: Sendable {
    private let state = Mutex<(pressed: Bool, flow: AccountFlowID?)>((false, nil))
    private let account: any AccountService

    public init(account: any AccountService) {
        self.account = account
    }

    public func press() {
        let flow = state.withLock { state in
            state.pressed = true
            return state.flow
        }
        if let flow {
            let account = account
            Task { try? await account.cancelSignIn(flow) }
        }
    }

    public var wasPressed: Bool {
        state.withLock(\.pressed)
    }

    func began(_ flow: AccountFlowID) async {
        let early = state.withLock { state in
            state.flow = flow
            return state.pressed
        }
        if early {
            try? await account.cancelSignIn(flow)
        }
    }
}

// `osmates account` and its subcommands, over osmatesd, which alone holds the account's tokens (ADR-0164).
public struct AccountCommandLine: Sendable {
    // osmatesd holds a browser sign-in's verifier as long.
    public static let appSignInLimit = Duration.seconds(600)
    static let poll = Duration.seconds(1)
    // Each wait for a code's outcome; osmatesd polls the account service meanwhile.
    static let outcomeWait = Duration.seconds(10)
    // osmatesd ends a code's flow once the account service says it expired; this bounds the command if it never does.
    static let codeGrace: TimeInterval = 60

    static let interrupted = CommandLineFailure.interrupted(ServiceError.accountSignInFailed(.cancelled).explanation)
    static let appWaitInterrupted = CommandLineFailure.interrupted(
        Explanation(
            problem: "Control-C stopped the wait for the sign-in.",
            suggestion: "Finish it on the page OSMates opened, or close that page."))

    let account: any AccountService
    let edition: any EditionSource
    let teamReports: (any TeamMacReportReading)?
    let now: @Sendable () -> Date

    public init(
        account: any AccountService, edition: any EditionSource, teamReports: (any TeamMacReportReading)? = nil,
        now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.account = account
        self.edition = edition
        self.teamReports = teamReports
        self.now = now
    }

    public func overview() async throws -> AccountOverview {
        try await overview(of: account.accountStatus())
    }

    // Read after the account's answer, so the edition is the one that answer gave. A build without the account sends
    // no report, so it shows none.
    func overview(of status: AccountStatus) async throws -> AccountOverview {
        let entitlement = try await edition.entitlement()
        guard status.availability != .notInThisBuild, let view = try? await teamReports?.teamReport(), view.team != nil
        else { return AccountOverview(account: status, entitlement: entitlement) }
        return AccountOverview(account: status, entitlement: entitlement, team: view)
    }

    // The report to the team the organization names, exactly as it goes, or as it would now.
    public func teamReport() async throws -> TeamMacReportView {
        _ = try await available()
        guard let teamReports else { throw ServiceError.accountUnavailable }
        let view = try await teamReports.teamReport()
        guard view.team != nil, view.report != nil else {
            throw CommandLineFailure.explained(
                Explanation(
                    problem: view.team == nil
                        ? "Your organization names no team for this Mac, so it sends no report."
                        : "osmatesd couldn't make the report to your team now.",
                    suggestion: view.team == nil
                        ? "An organization names one with the managed key OrganizationTeam." : nil))
        }
        return view
    }

    public func machineID() async throws -> AccountMachineID {
        guard let id = try await available().machineID else {
            throw CommandLineFailure.explained(Explanation(problem: "osmatesd couldn't read this Mac's machine ID."))
        }
        return AccountMachineID(machineID: id)
    }

    // A Mac already signed in says so and keeps its account; signing in to another takes a sign-out first.
    public func signIn(
        _ route: AccountSignInRoute, interrupt: AccountSignInInterrupt, openApp: (URL) async throws -> Void,
        show: (String) -> Void, appLimit: Duration = appSignInLimit
    ) async throws -> AccountOverview {
        let status = try await available()
        if status.availability == .signedIn {
            show("This Mac is already signed in.")
            return try await overview(of: status)
        }
        let signedIn =
            switch route {
            case .deviceCode: try await signInWithCode(interrupt: interrupt, show: show)
            case .app: try await signInInTheApp(interrupt: interrupt, openApp: openApp, show: show, limit: appLimit)
            }
        return try await overview(of: signedIn)
    }

    // Only the page and the code: the code's whole address would let a page someone else sent sign this Mac in.
    func signInWithCode(interrupt: AccountSignInInterrupt, show: (String) -> Void) async throws -> AccountStatus {
        if interrupt.wasPressed {
            throw Self.interrupted
        }
        let code = try await account.beginDeviceCode()
        await interrupt.began(code.flow)
        if !interrupt.wasPressed {
            let page = GuestText.escaped(code.verificationURI.absoluteString)
            show("Open \(page) and enter \(GuestText.escaped(code.userCode))")
        }
        let deadline = code.expiresAt.addingTimeInterval(Self.codeGrace)
        while true {
            let outcome: AccountDeviceCodeOutcome
            do {
                outcome = try await account.deviceCodeOutcome(code.flow, waitingUpTo: Self.outcomeWait)
            } catch {
                // osmatesd may have dropped the flow the Control-C cancelled.
                if interrupt.wasPressed {
                    throw Self.interrupted
                }
                throw error
            }
            switch outcome {
            case .signedIn(let status):
                return status
            case .failed(.cancelled) where interrupt.wasPressed:
                throw Self.interrupted
            case .failed(let problem):
                throw ServiceError.accountSignInFailed(problem)
            case .waiting where interrupt.wasPressed:
                try? await account.cancelSignIn(code.flow)
                throw Self.interrupted
            case .waiting where now() >= deadline:
                try? await account.cancelSignIn(code.flow)
                throw ServiceError.accountSignInFailed(.expired)
            case .waiting:
                continue
            }
        }
    }

    // The app holds the flow, so the command can only watch the status, and Control-C leaves the page to the person.
    func signInInTheApp(
        interrupt: AccountSignInInterrupt, openApp: (URL) async throws -> Void, show: (String) -> Void, limit: Duration
    ) async throws -> AccountStatus {
        if interrupt.wasPressed {
            throw Self.interrupted
        }
        do {
            try await openApp(AccountLink.signIn.url)
        } catch {
            throw CommandLineFailure.withSteps(
                Explanation(problem: "OSMates couldn't open its sign-in: \(error.localizedDescription)"),
                steps: [
                    CommandLineStep(
                        purpose: "sign in with a code in any browser instead",
                        command: "osmates account sign-in --device")
                ])
        }
        show("Sign in on the page OSMates opened.")
        let clock = ContinuousClock()
        let deadline = clock.now + limit
        while true {
            let status = try await account.accountStatus()
            if status.availability == .signedIn {
                return status
            }
            if interrupt.wasPressed {
                throw Self.appWaitInterrupted
            }
            if clock.now >= deadline {
                throw ServiceError.accountSignInFailed(.expired)
            }
            try await Task.sleep(for: min(Self.poll, max(.zero, deadline - clock.now)))
        }
    }

    // Settings' option to remove this Mac is off while its activation file holds its place, so this refuses it.
    public func signOut(removingThisMac: Bool) async throws -> AccountOverview {
        let status = try await available()
        guard status.availability == .signedIn else {
            if removingThisMac {
                throw Self.failure(for: .accountSignInRequired)
            }
            return try await overview(of: status)
        }
        if removingThisMac, let mac = status.thisMac, let until = mac.heldOffline(at: now()) {
            throw CommandLineFailure.withSteps(
                ServiceError.accountMacHeldOffline(name: mac.name, until: until).explanation,
                steps: [
                    CommandLineStep(
                        purpose: "sign out and leave this Mac on the account until then",
                        command: "osmates account sign-out")
                ])
        }
        return try await overview(of: account.signOut(removingThisMac: removingThisMac && status.thisMac != nil))
    }

    // This Mac first, then the most recently seen, as Settings lists them.
    public func macs() async throws -> [AccountMac] {
        try await offeringSignIn { try await account.macs().listed() }
    }

    // Removing this Mac signs it out, as Settings does. A Mac that held no place takes the one freed at once.
    public func removeMac(_ named: String, show: (String) -> Void) async throws -> AccountOverview {
        let mac = try Self.mac(named, in: try await offeringSignIn { try await account.macs() })
        if mac.isThisMac {
            let overview = try await signOut(removingThisMac: true)
            show("This Mac signed out, and its place on the account is free.")
            return overview
        }
        if let until = mac.heldOffline(at: now()) {
            throw ServiceError.accountMacHeldOffline(name: mac.name, until: until)
        }
        let before = try await overview()
        try await offeringSignIn { try await account.removeMac(mac.id) }
        show("\(GuestText.escaped(mac.name)) is off the account, and its place is free for another Mac.")
        guard before.account.holdsNoPlace(before.entitlement) else { return try await overview() }
        // The removal stands even when the account service can't be asked again now; the status says why.
        if let refreshed = try? await account.refresh() {
            return try await overview(of: refreshed)
        }
        return try await overview()
    }

    public func refresh() async throws -> AccountOverview {
        try await overview(of: offeringSignIn { try await account.refresh() })
    }

    // A build without the account refuses before the file is read, as every other subcommand does.
    public func importFile(at file: URL) async throws -> AccountOverview {
        _ = try await available()
        return try await overview(of: account.importFile(Self.contents(of: file)))
    }

    public static func contents(of file: URL) throws -> Data {
        do {
            return try AccountFile.contents(of: file)
        } catch let refused as ServiceError {
            throw refused
        } catch {
            throw CommandLineFailure.refused(
                "Can't read \(file.path(percentEncoded: false)): \(error.localizedDescription)")
        }
    }

    // Signed out, the account's commands are refused, and the command line can name the sign-in that fixes it.
    public static func failure(for error: ServiceError) -> CommandLineFailure {
        switch error {
        case .accountSignInRequired:
            .withSteps(
                error.explanation, steps: [CommandLineStep(purpose: "sign in", command: "osmates account sign-in")])
        default:
            .explained(error.explanation)
        }
    }

    // By its ID, its exact name, or its name in any case; two Macs of one name need the ID.
    static func mac(_ named: String, in macs: [AccountMac]) throws -> AccountMac {
        if let mac = macs.first(where: { $0.id.rawValue == named }) {
            return mac
        }
        var found = macs.filter { $0.name == named }
        if found.isEmpty {
            found = macs.filter { $0.name.compare(named, options: .caseInsensitive) == .orderedSame }
        }
        if let mac = found.first, found.count == 1 {
            return mac
        }
        let shown = GuestText.escaped(named)
        guard found.isEmpty else {
            throw CommandLineFailure.refused(
                "\(found.count) of the account's Macs are named \(shown). Give the ID of the one to remove: "
                    + found.map(\.id.rawValue).joined(separator: ", ") + ".")
        }
        let names = macs.listed().map { GuestText.escaped($0.name) }
        throw CommandLineFailure.refused(
            "The account has no Mac named \(shown)."
                + (names.isEmpty ? "" : " Its Macs: \(names.joined(separator: ", ")).")
        )
    }

    func available() async throws -> AccountStatus {
        let status = try await account.accountStatus()
        guard status.availability != .notInThisBuild else { throw ServiceError.accountUnavailable }
        return status
    }

    func offeringSignIn<Value>(_ body: () async throws -> Value) async throws -> Value {
        do {
            return try await body()
        } catch ServiceError.accountSignInRequired {
            throw Self.failure(for: .accountSignInRequired)
        }
    }
}
