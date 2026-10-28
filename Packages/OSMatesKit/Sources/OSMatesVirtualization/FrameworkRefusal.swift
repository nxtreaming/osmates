import Foundation
import OSMatesApplication
import OSMatesDomain
import Virtualization

// Virtualization.framework refuses a start past its limit of macOS machines with VZErrorVirtualMachineLimitExceeded
// and documents no number. A machine whose framework process has not ended yet may still hold its place, so the same
// start is tried again, each refused attempt returning at once (ADR-0104).
enum FrameworkRefusal {
    static let retries = 5
    static let interval = Duration.seconds(2)

    static func isMachineLimit(_ error: any Error) -> Bool {
        let error = error as NSError
        return error.domain == VZErrorDomain && error.code == VZError.Code.virtualMachineLimitExceeded.rawValue
    }

    static func isOutOfDiskSpace(_ error: any Error) -> Bool {
        let error = error as NSError
        return error.domain == VZErrorDomain && error.code == VZError.Code.outOfDiskSpace.rawValue
    }

    static func retrying(
        retries: Int = retries, every interval: Duration = interval,
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        refused: (Int) -> Void = { _ in }, isolation: isolated (any Actor)? = #isolation,
        _ attempt: () async throws -> Void
    ) async throws {
        var refusals = 0
        while true {
            do {
                return try await attempt()
            } catch  where isMachineLimit(error) {
                refusals += 1
                refused(refusals)
                guard refusals <= retries else { throw StartFailure.machineLimit }
                try await sleep(interval)
            }
        }
    }

    // VZVirtualMachine.h: a state that does not load leaves the machine as it was, so the same machine restores again.
    static func restoring(
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        refused: (Int) -> Void = { _ in }, failed: (NSError) -> Void = { _ in },
        isolation: isolated (any Actor)? = #isolation, _ attempt: () async throws -> Void
    ) async throws {
        do {
            try await retrying(sleep: sleep, refused: refused, attempt)
        } catch let error where error is StartFailure || error is FrameworkDeadline.Passed {
            throw error
        } catch {
            failed(error as NSError)
            throw restoreError(error)
        }
    }

    // What memory that does not load becomes: the limit, or a restore that leaves the machine to boot instead.
    static func restoreError(_ error: any Error) -> any Error {
        if let failure = error as? StartFailure { return failure }
        return isMachineLimit(error)
            ? StartFailure.machineLimit : MachineRestoreFailure.notRestored(error.localizedDescription)
    }

    // The name Finder shows for the volume that holds `file`, or its folder's path.
    static func volume(holding file: URL) -> String {
        let folder = file.deletingLastPathComponent()
        let values = try? folder.resourceValues(forKeys: [.volumeLocalizedNameKey])
        return values?.volumeLocalizedName ?? folder.path
    }

    // What a start the framework refused for any reason but the limit becomes; `disk` is the machine's first
    // writable disk, whose volume filled when the framework says it ran out of space.
    static func startError(_ error: any Error, disk: URL?) -> any Error {
        if error is VirtualizationError || error is StartFailure { return error }
        if isOutOfDiskSpace(error), let disk {
            return StartFailure.noRoom(volume: volume(holding: disk), available: nil)
        }
        return VirtualizationError.startFailed(error.localizedDescription)
    }
}
