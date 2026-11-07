import Foundation
import Observation

// The machine window's Take Snapshot sheet: a name and the memory over the machine's state as it is now, which the
// window passes it while it shows. A name another snapshot has waits for another, and the sheet cannot go while it
// takes one (ADR-0048, ADR-0079).
@MainActor
@Observable
public final class SnapshotSheetModel {
    public typealias Take = @MainActor (_ name: String?, _ includingMemory: Bool) async throws -> Void

    public var name = ""
    public var includesMemory: Bool
    public var condition: MachineCondition
    public private(set) var takenNames: Set<String> = []
    public private(set) var isTaking = false

    @ObservationIgnored private let taking: Take
    @ObservationIgnored private let names: @MainActor () async -> Set<String>

    // `names` are the machine's snapshots' names: none when osmatesd does not answer, which then refuses a taken one.
    public init(
        condition: MachineCondition, take: @escaping Take,
        names: @escaping @MainActor () async -> Set<String> = { [] }
    ) {
        self.condition = condition
        includesMemory = MachineActions(condition).snapshotMemory.includesByDefault
        taking = take
        self.names = names
    }

    public var trimmedName: String {
        name.trimmingCharacters(in: .whitespaces)
    }

    public var isNameTaken: Bool {
        takenNames.contains(trimmedName)
    }

    public var canTake: Bool {
        !isTaking && !isNameTaken && MachineActions(condition).allows(.takeSnapshot)
    }

    public var canCancel: Bool {
        !isTaking
    }

    // Memory only where the machine has it now.
    public var savesMemory: Bool {
        includesMemory && MachineActions(condition).snapshotMemory.canInclude
    }

    public func readTakenNames() async {
        takenNames = await names()
    }

    // False when the sheet cannot take one now; a failure throws.
    @discardableResult
    public func take() async throws -> Bool {
        guard canTake else { return false }
        let name = trimmedName
        let memory = savesMemory
        isTaking = true
        defer { isTaking = false }
        try await taking(name.isEmpty ? nil : name, memory)
        return true
    }
}
