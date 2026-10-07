import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

/// A `MachineControl` that records input and returns a fixed screenshot, by default an empty one of the
/// display's size.
public final class FakeMachineControl: MachineControl {
    private let display: DisplaySpec
    private let image: Screenshot?
    private let state = Mutex<(performed: [InputAction], screenshots: Int, snapshots: [URL])>(([], 0, []))

    public init(display: DisplaySpec = DisplaySpec(width: 1024, height: 768), screenshot: Screenshot? = nil) {
        self.display = display
        image = screenshot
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

    /// The directories snapshots were taken into, in order.
    public var snapshots: [URL] {
        state.withLock { $0.snapshots }
    }

    public func snapshot(into directory: URL, includingMemory: Bool) async throws {
        state.withLock { $0.snapshots.append(directory) }
    }
}
