import Foundation
import OSMatesDomain
import Testing

// ADR-0093 point 4: the files a bundle may hold keep their keys from the first release on.
@Suite struct AfterUpdateTests {
    @Test func roundTrips() throws {
        let mark = AfterUpdate(
            action: .resume, version: "0.2.0", signature: "aaaa1111", opensWindow: false, withoutNetwork: true)

        #expect(try AfterUpdate.decode(mark.encoded()) == mark)
    }

    @Test func anUnknownActionReadsStart() throws {
        let data = Data(#"{"action":"migrate","version":"0.3.0","signature":"bbbb2222","later":1}"#.utf8)

        let mark = try AfterUpdate.decode(data)
        #expect(mark.action == .start && mark.version == "0.3.0")
        #expect(mark.startOptions == StartOptions(), "a mark without the run's choices opens the window, with network")
    }

    @Test func startsWithTheRunsChoices() {
        let run = StartOptions(opensWindow: false, withoutNetwork: true)

        #expect(
            AfterUpdate(action: .start, build: AppBuild(version: "0.2.0", signature: "aaaa1111"), run: run)
                .startOptions == run)
    }

    @Test func itsKeysAreTheBootstrapsOwn() throws {
        let mark = AfterUpdate(
            action: .start, version: "0.2.0", signature: "aaaa1111", opensWindow: true, withoutNetwork: false)
        let keys = try #require(JSONSerialization.jsonObject(with: mark.encoded()) as? [String: Any]).keys

        #expect(Set(keys) == ["action", "version", "signature", "window", "withoutNetwork"])
    }
}

@Suite struct WorkerLockTests {
    @Test func roundTrips() throws {
        let lock = WorkerLock(pid: 77, build: "0.2.0 (aaaa1111)", machine: VirtualMachineID(), name: "debian")

        #expect(try JSONDecoder().decode(WorkerLock.self, from: JSONEncoder().encode(lock)) == lock)
    }

    // An installation's worker of an earlier build named its process alone.
    @Test func aPidOnlyLockDecodes() throws {
        let lock = try JSONDecoder().decode(WorkerLock.self, from: Data(#"{"pid":77}"#.utf8))

        #expect(lock == WorkerLock(pid: 77))
    }

    @Test func itsKeysAreTheBootstrapsOwn() throws {
        let lock = WorkerLock(pid: 77, build: "0.2.0 (aaaa1111)", machine: VirtualMachineID(), name: "debian")
        let keys = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(lock)) as? [String: Any]).keys

        #expect(Set(keys) == ["pid", "build", "machine", "name"])
    }
}
