import AppKit
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesHypervisor

// The person's keys, which the window hands the engine's view while it holds the keyboard (ADR-0048).
@Suite struct FramebufferKeyTests {
    final class Handed: Sendable {
        let actions = Mutex<[InputAction]>([])
    }

    @MainActor final class Keys {
        let view: FramebufferView
        private let handed = Handed()
        private let memory = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 4096)

        init() {
            let ramfb = Ramfb(memory: GuestMemory(base: 0x4000_0000, size: 4096, pointer: memory))
            let handed = handed
            view = FramebufferView(
                display: MachineDisplay(ramfb: ramfb),
                input: { action in handed.actions.withLock { $0.append(action) } })
        }

        var actions: [InputAction] { handed.actions.withLock { $0 } }

        isolated deinit {
            memory.deallocate()
        }

        func key(_ type: NSEvent.EventType, _ code: UInt16, flags: NSEvent.ModifierFlags = [], isRepeat: Bool = false) {
            guard
                let event = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                    characters: "", charactersIgnoringModifiers: "", isARepeat: isRepeat, keyCode: code)
            else {
                Issue.record("no event for \(code)")
                return
            }
            switch type {
            case .keyDown: view.keyDown(with: event)
            case .keyUp: view.keyUp(with: event)
            default: view.flagsChanged(with: event)
            }
        }
    }

    @Test @MainActor func handsKeysByTheirPlace() {
        let keys = Keys()

        keys.key(.keyDown, 0x00)
        keys.key(.keyDown, 0x00, isRepeat: true)
        keys.key(.keyUp, 0x00)
        keys.key(.keyDown, 0x69)
        keys.key(.keyUp, 0x69)

        #expect(keys.actions == [.keyDown(.a), .keyUp(.a), .keyDown(.f13), .keyUp(.f13)], "the guest repeats keys")
    }

    @Test @MainActor func tellsAModifiersPressFromItsRelease() {
        let keys = Keys()

        keys.key(.flagsChanged, 0x38, flags: .shift)
        keys.key(.flagsChanged, 0x3C, flags: .shift)
        keys.key(.flagsChanged, 0x38, flags: .shift)
        keys.key(.flagsChanged, 0x3C, flags: [])

        #expect(keys.actions == [.keyDown(.shift), .keyDown(.rightShift), .keyUp(.shift), .keyUp(.rightShift)])
    }

    // A PC keyboard's Caps Lock is a key the guest gets a press of each time, which turns its light on or off.
    @Test @MainActor func capsLockIsAPress() {
        let keys = Keys()

        keys.key(.flagsChanged, 0x39, flags: .capsLock)
        keys.key(.flagsChanged, 0x39, flags: [])

        #expect(keys.actions == [.press(Keystroke(.capsLock)), .press(Keystroke(.capsLock))])
    }

    @Test @MainActor func dropsKeysAPCKeyboardLacks() {
        let keys = Keys()

        keys.key(.flagsChanged, 0x3F, flags: .function)
        keys.key(.keyDown, 0x0A)

        #expect(keys.actions.isEmpty)
    }
}
