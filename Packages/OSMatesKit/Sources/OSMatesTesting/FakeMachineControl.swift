import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

public final class FakeMachineControl: MachineControl {
    private let display: DisplaySpec
    private let image: Screenshot?
    private let state = Mutex<(performed: [InputAction], screenshots: Int, snapshots: [URL])>(([], 0, []))
    public let guest: FakeGuestAgent

    public init(
        display: DisplaySpec = DisplaySpec(width: 1024, height: 768),
        screenshot: Screenshot? = nil,
        guest: FakeGuestAgent = FakeGuestAgent()
    ) {
        self.display = display
        image = screenshot
        self.guest = guest
    }

    public var performed: [InputAction] {
        state.withLock { $0.performed }
    }

    public var screenshots: Int {
        state.withLock { $0.screenshots }
    }

    public func screenshot() async throws -> Screenshot {
        state.withLock { $0.screenshots += 1 }
        return image ?? Screenshot(png: Data(), width: display.width, height: display.height)
    }

    public func perform(_ actions: [InputAction]) async throws {
        state.withLock { $0.performed.append(contentsOf: actions) }
    }

    public var snapshots: [URL] {
        state.withLock { $0.snapshots }
    }

    public func snapshot(into directory: URL, includingMemory: Bool) async throws {
        state.withLock { $0.snapshots.append(directory) }
    }

    public func run(_ command: GuestCommand) async throws -> GuestCommandResult {
        try await guest.run(command)
    }

    public func readFile(_ path: String, offset: UInt64, length: Int) async throws -> GuestFileChunk {
        try await guest.read(path, offset: offset, length: length)
    }

    public func writeFile(_ chunk: GuestFileWrite) async throws {
        try await guest.write(chunk)
    }

    public func guestInfo() async throws -> GuestInfo {
        try await guest.info()
    }
}
