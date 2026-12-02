import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Scripted machines, creations and free space, with the machine and free space reads `Notices` makes counted.
public final class FakeNoticeSource: NoticeSource, Sendable {
    private struct State {
        var machines: [NoticeMachine] = []
        var creations: [NoticeCreation] = []
        var space = VolumeSpace(name: "Macintosh HD", free: 500 << 30)
        var machineReads = 0
        var freeReads = 0
    }

    private let state = Mutex(State())

    public init() {}

    public func set(_ machines: [NoticeMachine]) {
        state.withLock { $0.machines = machines }
    }

    public func set(_ creations: [NoticeCreation]) {
        state.withLock { $0.creations = creations }
    }

    public func setFree(_ free: UInt64) {
        state.withLock { $0.space.free = free }
    }

    public var machineReads: Int { state.withLock { $0.machineReads } }

    public var freeReads: Int { state.withLock { $0.freeReads } }

    public func machines() async -> [NoticeMachine] {
        state.withLock {
            $0.machineReads += 1
            return $0.machines
        }
    }

    public func creations() async -> [NoticeCreation] {
        state.withLock { $0.creations }
    }

    public func freeSpace() async throws -> VolumeSpace {
        state.withLock {
            $0.freeReads += 1
            return $0.space
        }
    }
}
