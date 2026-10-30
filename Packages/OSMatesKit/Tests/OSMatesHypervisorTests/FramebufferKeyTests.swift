import AppKit
import OSMatesApplication
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesHypervisor

// The person's keys reach the engine only through the window's router, which lets go of what it pressed when capture
// ends; a key event AppKit hands the view itself goes nowhere (ADR-0054).
@Suite struct FramebufferKeyTests {
    final class Handed: Sendable {
        let actions = Mutex<[WindowInput]>([])
    }

    @Test @MainActor func takesNoKeysItself() {
        let memory = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 4096)
        defer { memory.deallocate() }
        let handed = Handed()
        let view = FramebufferView(
            display: MachineDisplay(ramfb: Ramfb(memory: GuestMemory(base: 0x4000_0000, size: 4096, pointer: memory))),
            input: { action in handed.actions.withLock { $0.append(action) } })

        for (type, code, flags) in [
            (NSEvent.EventType.flagsChanged, UInt16(0x37), NSEvent.ModifierFlags.command), (.keyDown, 0x00, []),
            (.keyUp, 0x00, []), (.flagsChanged, 0x37, []), (.flagsChanged, 0x39, .capsLock),
        ] {
            let event = NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
            switch type {
            case .keyDown: view.keyDown(with: event)
            case .keyUp: view.keyUp(with: event)
            default: view.flagsChanged(with: event)
            }
        }

        #expect(handed.actions.withLock { $0 }.isEmpty)
    }
}
