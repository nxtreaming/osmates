import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing
import Virtualization

@testable import OSMatesVirtualization

// ADR-0104: a start or a restore refused past the framework's macOS machines is tried every 2 seconds, 5 times more.
@Suite(.timeLimit(.minutes(1))) struct VirtualizationRefusalTests {
    static func error(_ code: VZError.Code) -> NSError {
        NSError(domain: VZErrorDomain, code: code.rawValue, userInfo: [NSLocalizedDescriptionKey: "refused"])
    }

    @Test func aStartRefusedTwiceStartsOnItsThirdTry() async throws {
        var attempts = 0
        var slept: [Duration] = []
        let sleep: (Duration) -> Void = { slept.append($0) }
        try await FrameworkRefusal.retrying(sleep: sleep) {
            attempts += 1
            if attempts <= 2 { throw Self.error(.virtualMachineLimitExceeded) }
        }
        #expect(attempts == 3 && slept == [.seconds(2), .seconds(2)])
    }

    @Test func sixRefusalsEndAtTheLimitWithinTenSeconds() async {
        var attempts = 0
        var slept: [Duration] = []
        let sleep: (Duration) -> Void = { slept.append($0) }
        await #expect(throws: StartFailure.machineLimit) {
            try await FrameworkRefusal.retrying(sleep: sleep) {
                attempts += 1
                throw Self.error(.virtualMachineLimitExceeded)
            }
        }
        #expect(attempts == 6 && slept == Array(repeating: .seconds(2), count: 5))
        #expect(slept.reduce(.zero, +) == .seconds(10))
    }

    @Test func anotherErrorIsNotTriedAgain() async {
        var attempts = 0
        await #expect(throws: NSError.self) {
            let sleep: (Duration) -> Void = { _ in }
            try await FrameworkRefusal.retrying(sleep: sleep) {
                attempts += 1
                throw Self.error(.invalidVirtualMachineConfiguration)
            }
        }
        #expect(attempts == 1)
    }

    @Test func aFullVolumeNamesTheDisksVolumeAndOtherErrorsStayFailedStarts() throws {
        let disk = FileManager.default.temporaryDirectory.appending(path: "disk.img")
        let full = FrameworkRefusal.startError(Self.error(.outOfDiskSpace), disk: disk)
        guard case .noRoom(let volume, nil)? = full as? StartFailure else { throw TestFailure() }
        #expect(volume == FrameworkRefusal.volume(holding: disk))
        #expect(!volume.isEmpty && !volume.hasPrefix("/"), "the volume's name, as the room checks give it")
        let other = FrameworkRefusal.startError(Self.error(.invalidVirtualMachineConfiguration), disk: disk)
        #expect(other as? VirtualizationError == .startFailed("refused"))
    }

    @Test func aRestoreRefusedForTheLimitIsTheLimitAndAnyOtherLeavesTheMachineToBoot() throws {
        #expect(
            FrameworkRefusal.restoreError(Self.error(.virtualMachineLimitExceeded)) as? StartFailure == .machineLimit)
        guard case .notRestored? = FrameworkRefusal.restoreError(Self.error(.restore)) as? MachineRestoreFailure
        else { throw TestFailure() }
    }

    // VZVirtualMachine.h: a state that does not load leaves the machine as it was, so the same machine restores again.
    @Test func aRestoreRefusedPastItsRetriesIsTheLimitAfterSixTries() async {
        var attempts = 0
        var failed: [NSError] = []
        let sleep: (Duration) -> Void = { _ in }
        let fail: (NSError) -> Void = { failed.append($0) }
        await #expect(throws: StartFailure.machineLimit) {
            try await FrameworkRefusal.restoring(sleep: sleep, failed: fail) {
                attempts += 1
                throw Self.error(.virtualMachineLimitExceeded)
            }
        }
        #expect(attempts == FrameworkRefusal.retries + 1)
        #expect(failed.isEmpty)
    }

    @Test func aRestoreRefusedTwiceRestoresOnItsThirdTryAndAnyOtherFailureLeavesTheMachineToBoot() async throws {
        var attempts = 0
        let sleep: (Duration) -> Void = { _ in }
        try await FrameworkRefusal.restoring(sleep: sleep) {
            attempts += 1
            if attempts <= 2 { throw Self.error(.virtualMachineLimitExceeded) }
        }
        #expect(attempts == 3)

        var failed: [Int] = []
        let fail: (NSError) -> Void = { failed.append($0.code) }
        do {
            try await FrameworkRefusal.restoring(sleep: sleep, failed: fail) {
                throw Self.error(.restore)
            }
            Issue.record("the restore succeeded")
        } catch {
            guard case .notRestored? = error as? MachineRestoreFailure else { throw TestFailure() }
        }
        #expect(failed == [VZError.Code.restore.rawValue])
    }

    @Test func restoreImageCodesAreWrongFiles() {
        for code in [VZError.Code.restoreImageLoadFailed, .invalidRestoreImage] {
            #expect(RestoreImageProblem(frameworkCode: code.rawValue) == .unreadable(code: code.rawValue))
        }
        #expect(
            RestoreImageProblem(frameworkCode: VZError.Code.installationRequiresUpdate.rawValue) == .needsHostUpdate)
        #expect(RestoreImageProblem(frameworkCode: VZError.Code.restore.rawValue) == nil)
    }
}

struct TestFailure: Error {}
