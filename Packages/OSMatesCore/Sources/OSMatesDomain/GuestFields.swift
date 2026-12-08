import Foundation

// A field in a value's JSON: keys joined by dots, `*` for any element of an array.
public struct GuestPath: Hashable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    public var keys: [String]

    public init(_ text: String) {
        keys = text.split(separator: ".").map(String.init)
    }

    public init(stringLiteral value: String) {
        self.init(value)
    }

    public func matches(_ path: [String]) -> Bool {
        path.count == keys.count && zip(keys, path).allSatisfy { key, step in key == "*" || key == step }
    }

    public var description: String {
        keys.joined(separator: ".")
    }
}

// The fields of what osmatesd reports that hold the guest's words, as their synthesized Codable names them (ADR-0102).
// A field the guest fills that is missing here shows unmarked, which the hostile guest's scans find.
public enum GuestFields {
    public static let guestInfo: [GuestPath] = [
        "hostname", "operatingSystem", "kernel", "sharesRoot", "addresses.*.interface",
    ]

    public static let readiness: [GuestPath] = ["clock.drifted.setError"]

    // A refused name came from the guest's query, ClientHello or request (ADR-0086).
    public static let egress: [GuestPath] = ["lastRefusal.destination"]
    // A refusal a program's result lists (ADR-0242).
    public static let egressBlock: [GuestPath] = ["destination"]

    // A macOS guest's locale/get (ADR-0125).
    public static let locale: [GuestPath] = [
        "timeZone", "user", "languages.*", "locale", "inputSource", "layout",
    ]

    // A machine's configuration: why a partition could not grow, and why a workspace's diff could not be taken.
    public static let configuration: [GuestPath] = ["partitionGrowth.problem", "workspace.outstanding"]

    // A snapshot keeps the growth its guest had yet to make, with the guest's reason.
    public static let snapshot: [GuestPath] = ["partitionGrowth.problem"]

    public static let machineInfo: [GuestPath] =
        [
            "agent.identity.version", "agent.identity.architecture", "agent.identity.failedUpdate.reason",
            "agent.update.failed.reason",
            "agent.session.user", "clipboard.channel.ready.user", "clipboard.channel.locked.user",
            "clipboard.channel.unavailable.reason", "clipboard.channel.failed.reason",
            "clipboard.lastCarry.leftOut.*.reason",
            "shares.*.problem", "shares.*.guestPath", "shares.*.unmounted", "shares.*.eventsOff",
            "rosetta.guest.failed.reason", "agent.trust.unavailable.reason",
        ] + under("agent.guest", guestInfo) + under("egress", egress) + under("agent.readiness", readiness)
        + under("agent.locale", locale)
        + under("configuration", configuration) + under("snapshots.*", snapshot)

    public static let event: [GuestPath] = [
        "kind.agentConnected.agent", "kind.agentUpdating.from", "kind.agentUpdateFailed.reason",
        "kind.signedIn.user", "kind.partitionGrown.volume", "kind.partitionGrowthWaits.reason",
        "kind.partitionGrowthFailed.reason", "kind.clockChanged.clock.drifted.setError", "kind.forwardRefused.reason",
        "kind.sharesMounted.root", "kind.sharesNotMounted.reason", "kind.shareReplayOff.reason",
        "kind.workspaceKept.reason", "kind.workspaceForgotten.reason", "kind.stopCodeShown.stopCode.name",
        "kind.guestKernelFault.fault.message", "kind.windowsDriversInstalled.report.results.*.output",
        "kind.windowsDriversNotInstalled.reason", "kind.rosettaNotRegistered.reason", "kind.guestRequest.snapshot",
        "kind.egressBlocked.block.destination", "kind.screenKeptOn.account", "kind.screenNotKeptOn.reason",
        "kind.returnPathsChanged.report.changes.*.path", "kind.returnPathsChanged.report.changes.*.now",
        "kind.returnPathsChanged.report.changes.*.before",
    ]

    // A snapshot a program in the guest took has its name and account from the guest, and the save before such a
    // program's revert names the guest's snapshot (ADR-0131).
    public static let guestSnapshot: [GuestPath] = [
        "name", "origin.guest.account", "origin.beforeGuestRevert.target",
    ]

    public static func snapshotFields(of record: SnapshotRecord) -> [GuestPath] {
        switch record.origin.kind {
        case .guest, .beforeGuestRevert: snapshot + guestSnapshot
        default: snapshot
        }
    }

    public static func under(_ prefix: GuestPath, _ paths: [GuestPath]) -> [GuestPath] {
        paths.map { GuestPath(prefix.description + "." + $0.description) }
    }

    public static func isGuest(_ path: [String], in list: [GuestPath]) -> Bool {
        list.contains { $0.matches(path) }
    }
}
