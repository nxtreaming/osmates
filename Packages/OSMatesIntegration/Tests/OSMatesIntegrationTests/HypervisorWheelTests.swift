import Foundation
import OSMatesDomain
import Testing

// agetty hangs up the serial port when it starts, so the probe opens it again for each line.
extension IntegrationTests.HypervisorEngine {
    static let wheelProbe = """
        python3 - <<'PYTHON'
        import os, select, struct, time
        def say(*words):
            with open('/dev/ttyAMA0', 'w') as console:
                print(*words, file=console, flush=True)
        def devices():
            found = {}
            for block in open('/proc/bus/input/devices').read().split('\\n\\n'):
                name, handlers, bits = '', '', {}
                for line in block.splitlines():
                    if line.startswith('N: Name='):
                        name = line[8:].strip('"')
                    elif line.startswith('H: Handlers='):
                        handlers = line[12:]
                    elif line.startswith('B: '):
                        key, _, value = line[3:].partition('=')
                        bits[key] = value.split()[-1]
                for wanted in ('OSMates USB Tablet', 'OSMates USB Mouse'):
                    if wanted in name:
                        event = next(word for word in handlers.split() if word.startswith('event'))
                        found[wanted.replace(' ', '-')] = (event, bits.get('REL', '0'), bits.get('ABS', '0'))
            return found
        found = devices()
        while len(found) < 2:
            time.sleep(0.5)
            found = devices()
        nodes = {}
        for name, (event, rel, absolute) in sorted(found.items()):
            say('POINTER-DEVICE', name, rel, absolute)
            nodes[os.open('/dev/input/' + event, os.O_RDONLY)] = name
        say('POINTER-READY')
        while True:
            ready, _, _ = select.select(list(nodes), [], [])
            for node in ready:
                _, _, kind, code, value = struct.unpack('qqHHi', os.read(node, 24))
                if kind in (2, 3):
                    say('POINTER-EVENT', nodes[node], kind, code, value)
        PYTHON
        """

    // Linux's input-event-codes.h.
    static let relX = 0
    static let relY = 1
    static let relWheel = 8
    static let relWheelHiRes = 11
    static let relHWheelHiRes = 12
    static let absX = 0

    @Test(.timeLimit(.minutes(15)))
    func scrollsInPartsOfANotchOnUbuntu() async throws {
        let environment = try #require(environment)
        let (spec, files) = try await environment.startEngineLinux(
            named: "uefi-wheel", display: DisplaySpec(width: 1280, height: 800), running: Self.wheelProbe,
            network: nil)
        defer { remove(files) }
        defer { environment.stop(spec) }
        func lines(_ prefix: String) -> [[Substring]] {
            Self.text(of: environment.console(of: spec)).split(separator: "\n").compactMap { line in
                line.range(of: prefix + " ").map { line[$0.upperBound...].split(separator: " ") }
            }
        }
        #expect(
            try await environment.eventually(timeout: .seconds(300)) {
                Self.text(of: environment.console(of: spec)).contains("POINTER-READY")
            }, "\(Self.text(of: environment.console(of: spec)).suffix(2000))")

        // The bits /proc/bus/input/devices lists, the lowest word.
        let bits = Dictionary(
            uniqueKeysWithValues: lines("POINTER-DEVICE").compactMap { words -> (String, (Int, Int))? in
                guard words.count == 3, let rel = Int(words[1], radix: 16), let absolute = Int(words[2], radix: 16)
                else { return nil }
                return (String(words[0]), (rel, absolute))
            })
        let tablet = try #require(bits["OSMates-USB-Tablet"], "\(lines("POINTER-DEVICE"))")
        let mouse = try #require(bits["OSMates-USB-Mouse"], "\(lines("POINTER-DEVICE"))")
        func has(_ mask: Int, _ code: Int) -> Bool { mask & 1 << code != 0 }
        #expect(has(tablet.1, Self.absX) && has(tablet.0, Self.relWheelHiRes) && has(tablet.0, Self.relHWheelHiRes))
        #expect(has(mouse.0, Self.relX) && has(mouse.0, Self.relY) && has(mouse.0, Self.relWheelHiRes))
        #expect(!has(mouse.1, Self.absX), "the mouse is a device of its own, not the tablet's collection")

        // Each scroll's REL events from the tablet, in any order within it: REL_WHEEL comes as 120 add up.
        var seen = 0
        func scroll(_ arguments: [String], expecting expected: [[Int]]) async throws {
            try IntegrationEnvironment.run(environment.cli, ["vm", "scroll", spec.name, "640", "400"] + arguments)
            let wheel = {
                lines("POINTER-EVENT").filter { $0.count == 4 && $0[0] == "OSMates-USB-Tablet" && $0[1] == "2" }
            }
            _ = try await environment.eventually(timeout: .seconds(10)) { wheel().count >= seen + expected.count }
            try await Task.sleep(for: .milliseconds(300))
            let events = wheel().dropFirst(seen).map { [Int($0[2]) ?? -1, Int($0[3]) ?? 0] }
            seen = wheel().count
            #expect(
                events.sorted { $0.lexicographicallyPrecedes($1) }
                    == expected.sorted { $0.lexicographicallyPrecedes($1) }, "\(arguments)")
        }
        try await scroll(["--dy", "0.25"], expecting: [[Self.relWheelHiRes, -30]])
        try await scroll(["--dy", "0.25"], expecting: [[Self.relWheelHiRes, -30]])
        try await scroll(["--dy", "0.25"], expecting: [[Self.relWheelHiRes, -30]])
        try await scroll(["--dy", "0.25"], expecting: [[Self.relWheelHiRes, -30], [Self.relWheel, -1]])
        try await scroll(["--dx", "0.5"], expecting: [[Self.relHWheelHiRes, 60]])
        try await scroll(["--dy", "1"], expecting: [[Self.relWheelHiRes, -120], [Self.relWheel, -1]])
        try await scroll(
            ["--dy", "3"],
            expecting: Array(repeating: [[Self.relWheelHiRes, -120], [Self.relWheel, -1]], count: 3).flatMap { $0 })
        #expect(!lines("POINTER-EVENT").contains { $0.first == "OSMates-USB-Mouse" }, "agents never use the mouse")
    }
}
