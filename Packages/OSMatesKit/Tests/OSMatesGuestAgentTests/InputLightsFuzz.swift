import Foundation
import OSMatesDomain
import OSMatesTesting

@testable import OSMatesGuestAgent

// The keyboard's lights as the agent's input connection sends them, in pieces the first byte sizes: only lights Linux
// numbers come out, a change is all of them then, and at most part of an event waits (ADR-0175).
enum InputLightsFuzz {
    static let target = FuzzTarget(
        name: "input-lights", maximumSize: 1 << 12, words: [0, 1, 0x0F, 0x10, 0x11, 0xFFFF],
        tokens: [
            LinuxInputEvent(type: LinuxInputEvent.ledType, code: 1, value: 1).bytes, LinuxInputEvent.report.bytes,
        ],
        seeds: seeds
    ) { bytes in
        guard let size = bytes.first else { return }
        var lights = GuestInputLights()
        let rest = Array(bytes.dropFirst())
        let piece = max(1, Int(size))
        for start in stride(from: 0, to: rest.count, by: piece) {
            let changes: [Set<UInt16>]
            do {
                changes = try lights.read(Data(rest[start..<min(start + piece, rest.count)]))
            } catch {
                return
            }
            for lit in changes where !lit.allSatisfy({ $0 <= LinuxInputDevices.ledMaximum }) {
                fatalError("input-lights: a light Linux does not number")
            }
        }
    }

    static func lights(_ lit: [UInt16]) -> [UInt8] {
        (0...4).flatMap { code in
            LinuxInputEvent(
                type: LinuxInputEvent.ledType, code: UInt16(code), value: lit.contains(UInt16(code)) ? 1 : 0
            )
            .bytes
        } + LinuxInputEvent.report.bytes
    }

    static let seeds: [FuzzSeed] = [
        FuzzSeed("caps-lock", [8] + lights([1])),
        FuzzSeed("in-parts", [3] + lights([0, 1]) + lights([])),
        FuzzSeed("cut", [16] + Array(lights([2]).prefix(13))),
        FuzzSeed("not-a-light", [8] + LinuxInputEvent.key(30, isDown: true).bytes + LinuxInputEvent.report.bytes),
        FuzzSeed("report-alone", [8] + LinuxInputEvent.report.bytes),
        FuzzSeed("past-the-lights", [8] + LinuxInputEvent(type: LinuxInputEvent.ledType, code: 16, value: 1).bytes),
    ]
}
