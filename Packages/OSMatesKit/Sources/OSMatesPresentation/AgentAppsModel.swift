import Foundation
import OSMatesDomain
import Observation

// The sheet plans before it applies, and plans again when a file changed meanwhile (ADR-0107 point 2).
@MainActor
@Observable
public final class AgentAppsModel {
    public enum Action: Hashable, Sendable {
        case connect, change, disconnect
    }

    public struct Sheet: Identifiable {
        public enum Phase: Hashable, Sendable {
            case planning, ready, applying
        }

        public let id = UUID()
        public var app: AgentApp
        public var action: Action
        public var profile: AgentProfile
        public var plan: AgentAppPlan?
        public var phase: Phase
        // Why planning or applying failed; a plan that fails leaves nothing to apply.
        public var failure: (any Error)?
        // A file changed between the sheet and Connect, so the change shown was made again.
        public var replanned = false
        public var terminalCommand: String

        // The program the plan needs and no folder has, which Terminal reaches.
        public var needsTerminal: Bool {
            plan?.missing != nil
        }

        public var canApply: Bool {
            phase == .ready && plan.map { !$0.isEmpty && $0.missing == nil } == true
        }
    }

    // What an apply did, which the pane announces: each its own, so a second Connect of one app is announced too.
    public struct Done: Identifiable, Sendable {
        public let id = UUID()
        public var app: AgentApp
        public var action: Action

        public init(app: AgentApp, action: Action) {
            self.app = app
            self.action = action
        }
    }

    public private(set) var apps: [AgentApp] = []
    public var sheet: Sheet?
    public private(set) var done: Done?
    // What else follows an apply, as the welcome's request to notify after the first Connect (ADR-0236).
    @ObservationIgnored public var whenApplied: (@MainActor (Done) -> Void)?
    @ObservationIgnored private let setup: AgentAppsSetup
    @ObservationIgnored private var applying: Task<Void, any Error>?

    public init(setup: AgentAppsSetup) {
        self.setup = setup
    }

    public var canRegister: Bool {
        setup.canRegister
    }

    public func apps(_ installed: AgentApp.Installed) -> [AgentApp] {
        apps.filter { $0.installed == installed }
    }

    public var canConnect: Bool {
        setup.canRegister && sheet == nil
    }

    // Read again when the pane appears and when the app becomes active: the person may have changed a file.
    public func refresh() async {
        let setup = setup
        apps = await Task.detached { setup.apps() }.value
    }

    public func connect(_ app: AgentApp) async {
        await open(app, .connect, profile: app.profile ?? .full)
    }

    public func change(_ app: AgentApp) async {
        await open(app, .change, profile: app.profile ?? .full)
    }

    public func disconnect(_ app: AgentApp) async {
        await open(app, .disconnect, profile: app.profile ?? .full)
    }

    // The tools stay as they are while an apply runs.
    public func choose(_ profile: AgentProfile) async {
        guard var sheet, sheet.action != .disconnect, sheet.phase != .applying, sheet.profile != profile else { return }
        sheet.profile = profile
        sheet.terminalCommand = setup.terminalCommand(sheet.app.id, profile)
        self.sheet = sheet
        await plan()
    }

    // Off the main actor; Cancel ends it, and with it a command such as `claude`.
    public func apply() async {
        guard applying == nil, let current = sheet, current.canApply, let plan = current.plan else { return }
        sheet?.phase = .applying
        sheet?.failure = nil
        let task = Task.detached { try await plan.apply() }
        applying = task
        do {
            try await task.value
            applying = nil
            guard sheet?.id == current.id else { return }
            let applied = Done(app: current.app, action: current.action)
            done = applied
            sheet = nil
            await refresh()
            whenApplied?(applied)
        } catch is CancellationError {
            applying = nil
        } catch is AgentAppsSetup.ChangedSincePlan {
            applying = nil
            guard sheet?.id == current.id else { return }
            sheet?.replanned = true
            await self.plan()
        } catch {
            applying = nil
            guard sheet?.id == current.id else { return }
            sheet?.failure = error
            sheet?.phase = .ready
            await refresh()
        }
    }

    public func cancel() {
        applying?.cancel()
        applying = nil
        sheet = nil
    }

    private func open(_ app: AgentApp, _ action: Action, profile: AgentProfile) async {
        guard sheet == nil else { return }
        sheet = Sheet(
            app: app, action: action, profile: profile, phase: .planning,
            terminalCommand: setup.terminalCommand(app.id, profile))
        await plan()
    }

    private func plan() async {
        guard let current = sheet else { return }
        sheet?.phase = .planning
        let setup = setup
        let profile = current.action == .disconnect ? nil : current.profile
        let id = current.app.id
        let result = await Task.detached { Result { try setup.plan(id, profile) } }.value
        guard sheet?.id == current.id, sheet?.profile == current.profile else { return }
        switch result {
        case .success(let plan):
            sheet?.plan = plan
            sheet?.failure = nil
        case .failure(let error):
            sheet?.plan = nil
            sheet?.failure = error
        }
        sheet?.phase = .ready
    }
}
