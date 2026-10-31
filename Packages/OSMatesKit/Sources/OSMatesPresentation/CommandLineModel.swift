import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// Settings > General > Command Line: two independent switches, as SSH's, for the link and the PATH (ADR-0127 point 4).
@MainActor
@Observable
public final class CommandLineModel {
    public enum Shape: Hashable, Sendable {
        // Homebrew's or the guide's link, and no personal one: a row that names it.
        case homebrew(CommandLineLink)
        case byHand(CommandLineLink)
        case switches
    }

    public enum LinkNote: Hashable, Sendable {
        case off
        case on
        case anotherCopy(app: String, version: String)
        case goneCopy(app: String)
        case notOurs
        case readOnly
        case serviceElsewhere(version: String, app: String)
    }

    public private(set) var state = CommandLineState(personal: .none)
    public private(set) var shell = CommandLineSetup.Shell(kind: .makes(file: "~/.zprofile"))
    // The lines a file that can't be written needs from the person.
    public private(set) var handLines: CommandLineSetup.ReadOnlyFile?
    public private(set) var failure: Explanation?
    // One write at a time: the switches show the state on disk only once its refresh lands.
    public private(set) var isChanging = false
    private var refreshes = 0
    private let setup: CommandLineSetup
    private let situation: @MainActor () -> UpdateSituation

    public init(setup: CommandLineSetup, situation: @escaping @MainActor () -> UpdateSituation) {
        self.setup = setup
        self.situation = situation
    }

    public var personalLink: String { setup.personalLink }
    public var folder: String { setup.folder }

    public var shape: Shape {
        guard state.personal == .none else { return .switches }
        if let link = state.homebrew { return .homebrew(link) }
        if let link = state.byHand { return .byHand(link) }
        return .switches
    }

    public var isLinked: Bool { state.personal == .thisApp }

    public var canChangeLink: Bool { !isChanging && state.blocked == nil && state.personal != .notOurs }

    public var linkNote: LinkNote {
        switch (state.personal, state.blocked) {
        case (.notOurs, _): .notOurs
        case (_, .readOnly?): .readOnly
        case (_, .serviceElsewhere(let identity)?):
            .serviceElsewhere(version: identity.build.version, app: setup.display(identity.application))
        case (.none, nil): .off
        case (.thisApp, nil): .on
        case (.anotherCopy(let app, let version?), nil): .anotherCopy(app: setup.display(app), version: version)
        case (.anotherCopy(let app, nil), nil): .goneCopy(app: setup.display(app))
        }
    }

    // A link alone runs nothing by name until the shell looks in ~/.local/bin.
    public var asksForThePath: Bool { isLinked && state.pathLines == .off }

    public var isPathOn: Bool { state.pathLines == .on }

    // The PATH switch, which Homebrew's and the guide's rows show only while its lines are in.
    public var showsPathSwitch: Bool {
        guard case .switches = shape else { return isPathOn }
        if case .unsupported = state.pathLines { return false }
        return true
    }

    public var unsupportedShell: String? {
        if case .unsupported(let shell) = state.pathLines { shell } else { nil }
    }

    public var canChangePath: Bool { !isChanging && shell.unreadable == nil }

    // Only the latest refresh lands, as a slow volume can hold an earlier one past a later one.
    public func refresh() async {
        refreshes += 1
        let number = refreshes
        let setup = setup
        let elsewhere = serviceElsewhere
        let read = await Task.detached { (setup.state(elsewhere), setup.shell()) }.value
        guard number == refreshes else { return }
        (state, shell) = read
    }

    public func setLinked(_ linked: Bool) async {
        // The switch may show a state read before the update check that found another copy running the service.
        guard !linked || serviceElsewhere == nil else {
            await refresh()
            return
        }
        let write = linked ? setup.link : setup.unlink
        await change { try write() }
    }

    public func setPathOn(_ on: Bool) async {
        let write = on ? setup.addPath : setup.removePath
        await change { try write() }
    }

    // After the launch's first update check, which says whether another copy runs the service (ADR-0127 point 5).
    public func repairAtLaunch(after situation: UpdateSituation) async {
        switch situation {
        case .otherCopy, .replaced, .readOnly:
            break
        default:
            if let repair = setup.repair {
                _ = await Task.detached { try? repair() }.value
            }
        }
        await refresh()
    }

    private var serviceElsewhere: ServiceIdentity? {
        if case .otherCopy(let identity) = situation() { identity } else { nil }
    }

    private func change(_ write: @escaping @Sendable () throws -> Void) async {
        guard !isChanging else { return }
        isChanging = true
        defer { isChanging = false }
        let result = await Task.detached { Result { try write() } }.value
        switch result {
        case .success:
            (handLines, failure) = (nil, nil)
        case .failure(let file as CommandLineSetup.ReadOnlyFile):
            (handLines, failure) = (file, nil)
        case .failure(let error):
            (handLines, failure) = (nil, Explanation(error))
        }
        await refresh()
    }
}
