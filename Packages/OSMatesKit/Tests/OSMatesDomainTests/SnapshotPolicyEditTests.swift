import Foundation
import OSMatesDomain
import Testing

// A policy change carries only the fields it gives, which osmatesd sets on the policy it has (ADR-0079).
@Suite struct SnapshotPolicyEditTests {
    @Test func setsOnlyItsFields() {
        let policy = SnapshotPolicy(beforeReverting: true, schedule: .daily, includesMemory: false, keep: 5)

        #expect(
            SnapshotPolicyEdit(keep: 2).applied(to: policy)
                == SnapshotPolicy(
                    beforeReverting: true, schedule: .daily, includesMemory: false, keep: 2))
        #expect(
            SnapshotPolicyEdit(beforeReverting: false, includesMemory: true).applied(to: policy)
                == SnapshotPolicy(
                    beforeReverting: false, schedule: .daily, includesMemory: true, keep: 5))
        #expect(SnapshotPolicyEdit().applied(to: policy) == policy && SnapshotPolicyEdit().isEmpty)
        #expect(SnapshotPolicyEdit(.standard).applied(to: policy) == .standard, "every field: the policy as a whole")
    }

    @Test func checksOnlyTheKeepItGives() throws {
        try SnapshotPolicyEdit(schedule: .hourly).validate()
        try SnapshotPolicyEdit(keep: 50).validate()
        #expect(throws: SnapshotPolicyError.keepOutOfRange(0)) { try SnapshotPolicyEdit(keep: 0).validate() }
        #expect(throws: SnapshotPolicyError.keepOutOfRange(51)) { try SnapshotPolicyEdit(keep: 51).validate() }
    }

    @Test func saysOnlyItsFields() {
        #expect(SnapshotPolicyEdit(keep: 3).description == "keep 3")
        #expect(
            MachineSettingChange.snapshotPolicy(SnapshotPolicyEdit(schedule: .daily, includesMemory: true)).description
                == "snapshot policy every daily, memory on")
        #expect(
            AuditDetail.settingChange(.snapshotPolicy(SnapshotPolicyEdit(keep: 3)))["snapshotPolicy"]
                == AuditValue("keep 3"))
    }

    @Test func roundTripsWithoutTheFieldsItLeaves() throws {
        let edit = SnapshotPolicyEdit(keep: 3)
        let data = try JSONEncoder().encode(MachineSettingChange.snapshotPolicy(edit))
        #expect(try JSONDecoder().decode(MachineSettingChange.self, from: data) == .snapshotPolicy(edit))
        #expect(!String(decoding: data, as: UTF8.self).contains("schedule"))
    }
}

// A share's Read Only flag changes alone; osmatesd keeps the folder it has (ADR-0043).
extension MachineSettingChangeTests {
    @Test func flipsOnlyTheReadOnlyFlagOfTheNamedShare() throws {
        var machine = Self.machine(.linux)
        machine.shares = [
            SharedFolder(name: "src", folder: URL(filePath: "/Users/alex/src")),
            SharedFolder(name: "docs", folder: URL(filePath: "/Users/alex/Documents")),
        ]
        var spec = Self.spec(of: machine)
        let change = MachineSettingChange.shareReadOnly(name: "SRC", readOnly: true)

        try change.validate(for: spec)
        change.apply(to: &machine)
        change.apply(to: &spec)

        #expect(machine.shares.map(\.readOnly) == [true, false])
        #expect(machine.shares.map(\.folder.path) == ["/Users/alex/src", "/Users/alex/Documents"])
        #expect(spec.shares?.map(\.readOnly) == [true, false])
        #expect(change.timing == .live && change.givenShare == "SRC")
        #expect(change.description == "share SRC read-only")
        #expect(
            AuditDetail.settingChange(change)["shareReadOnly"]
                == .object(["name": AuditValue("SRC"), "readOnly": AuditValue(true)]))
        #expect(throws: SharedFolderError.noSuchShare("tmp")) {
            try MachineSettingChange.shareReadOnly(name: "tmp", readOnly: true).validate(for: spec)
        }
    }
}
