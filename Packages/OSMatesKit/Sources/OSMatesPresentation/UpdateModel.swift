import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The update's sheet, the library's pending view and Relaunch (ADR-0093 points 8 and 17).
@MainActor
@Observable
public final class UpdateModel {
    public struct Row: Identifiable, Hashable, Sendable {
        public var id: String
        public var name: String
        public var kind: UpdateItemKind
        public var state: String
        public var choices: [UpdateChoice]
        public var choice: UpdateChoice?
        // Why Suspend is not offered, or not the default.
        public var why: String?
        public var step: UpdateStep
        public var reason: String?
        // The version of a worker of another build that runs it.
        public var build: String?
    }

    // A machine the update brought back from its disk, or could not start, which the app tells the person of.
    public struct Problem: Hashable, Sendable {
        public var machine: String
        public var detail: String
    }

    // What a click on the call to finish opens in this copy of the app: the library with the update's sheet. It shares
    // the app's scheme with a question's link, under a host of its own (ADR-0111).
    public nonisolated static let link: URL = {
        var components = URLComponents()
        components.scheme = ApprovalID.scheme
        components.host = linkHost
        guard let url = components.url else { preconditionFailure("The update's link is made of known parts.") }
        return url
    }()
    nonisolated static let linkHost = "update"

    public nonisolated static func isLink(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return components.scheme?.lowercased() == ApprovalID.scheme && components.host == linkHost
            && components.path.isEmpty && components.query == nil && components.fragment == nil
            && components.user == nil && components.password == nil && components.port == nil
    }

    public private(set) var situation = UpdateSituation.current
    // situation is the first check's from then on, not the default before it.
    public private(set) var hasChecked = false
    public private(set) var rows: [Row] = []
    // The version installed, and the one osmatesd still runs.
    public private(set) var installedVersion: String?
    public private(set) var runningVersion: String?
    public private(set) var isFinishing = false
    public private(set) var failure: String?
    public var isSheetShown = false
    private var shownThisLaunch = false
    private var choices: [String: UpdateChoice] = [:]
    // By name, as osmatesd keeps a bring back's machines.
    private var announced: Set<String> = []
    private let transition: UpdateTransition
    private let relaunchApp: @MainActor () -> Void
    private let announce: @MainActor (Problem) -> Void

    public init(
        transition: UpdateTransition, installedVersion: String?, relaunch: @escaping @MainActor () -> Void,
        announce: @escaping @MainActor (Problem) -> Void = { _ in }
    ) {
        self.transition = transition
        self.installedVersion = installedVersion
        relaunchApp = relaunch
        self.announce = announce
    }

    // At launch and each time the app becomes active. A check or a finish is a run of its own, which announces a
    // machine once (B-D19).
    public func check() async {
        guard !isFinishing else { return }
        announced = []
        show(await transition.check())
        hasChecked = true
    }

    private func show(_ situation: UpdateSituation) {
        self.situation = situation
        switch situation {
        case .pending(let identity, let plan, let offers):
            runningVersion = identity.build.version
            rows = Self.rows(plan, offers: offers, choices: choices)
            if !shownThisLaunch {
                shownThisLaunch = true
                isSheetShown = true
            }
        case .readOnly(let identity):
            runningVersion = identity.build.version
        case .finishing(let plan):
            rows = Self.rows(plan, offers: [], choices: choices)
        case .bringingBack(let machines):
            for machine in machines {
                announceProblem(of: machine)
            }
        case .failed(let reason):
            failure = reason
        case .notBack(let machines):
            for machine in machines {
                announceProblem(of: machine)
            }
            rows = []
            failure = nil
        case .current:
            rows = []
            failure = nil
        case .replaced, .otherCopy, .needsApproval, .unavailable:
            break
        }
    }

    // Only a start from the disk or one that failed is worth a notification.
    private func announceProblem(of machine: BringBack) {
        guard !announced.contains(machine.name), let detail = machine.detail else { return }
        guard machine.step == .failed || (machine.step == .started && machine.fromDisk) else { return }
        announced.insert(machine.name)
        announce(Problem(machine: machine.name, detail: detail))
    }

    private static func rows(_ plan: UpdatePlan, offers: [UpdatePlan.Offer], choices: [String: UpdateChoice]) -> [Row] {
        let byID = Dictionary(offers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return plan.items.map { item in
            let offer = byID[item.id]
            let chosen = choices[item.id].flatMap { offer?.choices.contains($0) == true ? $0 : nil }
            return Row(
                id: item.id, name: item.name, kind: item.kind, state: item.state, choices: offer?.choices ?? [],
                choice: chosen ?? offer?.defaultChoice, why: offer?.why, step: item.step, reason: item.reason,
                build: item.build)
        }
    }

    public func choose(_ choice: UpdateChoice, for id: String) {
        guard let index = rows.firstIndex(where: { $0.id == id }), rows[index].choices.contains(choice) else { return }
        choices[id] = choice
        rows[index].choice = choice
    }

    // The sheet goes and the library shows what holds the update; the earlier osmatesd runs on.
    public func later() {
        isSheetShown = false
    }

    // A link or a menu with nothing to finish opens nothing.
    public func change() {
        guard canFinish else { return }
        isSheetShown = true
    }

    public var canFinish: Bool {
        switch situation {
        case .pending, .failed: !isFinishing
        default: false
        }
    }

    // The library shows the update instead of a machine's detail while it is not finished, or the app was replaced.
    public var showsPending: Bool {
        switch situation {
        case .pending, .finishing, .bringingBack, .readOnly, .needsApproval, .replaced, .otherCopy: true
        case .failed: !rows.isEmpty || isFinishing
        case .current, .notBack, .unavailable: false
        }
    }

    public func finish() async {
        guard canFinish else { return }
        isFinishing = true
        isSheetShown = false
        failure = nil
        announced = []
        let chosen = Dictionary(uniqueKeysWithValues: rows.compactMap { row in row.choice.map { (row.id, $0) } })
        let result: UpdateSituation
        do {
            result = try await transition.finish(choices: chosen) { [weak self] situation in
                await self?.show(situation)
            }
        } catch {
            result = .failed((error as? UpdateTransitionError)?.description ?? String(describing: error))
        }
        isFinishing = false
        // A step that failed leaves the update to the person's next choice, with the choices it has now.
        guard case .failed(let reason) = result else { return show(result) }
        show(await transition.check())
        failure = reason
    }

    public func relaunch() {
        relaunchApp()
    }
}
