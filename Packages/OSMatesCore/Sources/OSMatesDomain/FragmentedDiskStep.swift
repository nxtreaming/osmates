import Foundation

// What a running Windows machine on a disk that may stall it was asked for, which the person can ask for again with
// force (ADR-0053).
public enum FragmentedDiskStep: Codable, Hashable, Sendable {
    case snapshot(name: String?, memory: Bool)
    case clone(name: String)
    case deleteSnapshot(String)

    enum DeleteSnapshotCodingKeys: String, CodingKey { case _0 = "snapshot" }
}

extension FragmentedDiskStep: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case snapshot, clone, deleteSnapshot
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .snapshot: .snapshot
        case .clone: .clone
        case .deleteSnapshot: .deleteSnapshot
        }
    }
}
