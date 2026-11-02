import CryptoKit
import Foundation
import OSMatesTesting

@testable import OSMatesDomain

// A recorded program's output as osmatesd writes it into a cast: chunks of stdout and stderr at growing times under a
// limit from the input, then the end. Each event is a time, `o` or `m` and a string; what was returned is what
// `kept` and `sha256` say; nothing shows after the cut; and the output, read as a terminal reads it, opens no DCS, SOS,
// PM or APC string and no OSC but a title's (ADR-0101, ADR-0103).
enum CastWriterFuzz {
    static let target = FuzzTarget(
        name: "cast-writer", maximumSize: 16384,
        words: [0x1B, 0x07, 0x9C, 0x9D, 0x90, 0x98, 0x9E, 0x9F, 0x18, 0x1A],
        tokens: [
            "\u{1B}]", "\u{1B}P", "\u{1B}X", "\u{1B}^", "\u{1B}_", "\u{1B}\\", "\u{1B}[", "\u{9D}", "\u{90}", "\u{98}",
            "\u{9E}", "\u{9F}", "\u{9C}", "\u{7}", "52;", "0;", "1;", "2;", "1337;", "5522;", "\r\n", "\u{18}",
            "\u{1A}",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let limit = 1 + UInt64(input.integer(UInt16.self) % 16384)
        var chunks: [(GuestOutputStream, Data, Double)] = []
        var seconds = 0.0
        while !input.isExhausted {
            let stream: GuestOutputStream = input.flag() ? .standardError : .standardOutput
            seconds += Double(input.byte()) / 16
            chunks.append((stream, Data(input.bytes(upTo: 4096)), seconds))
        }
        let written = write(chunks, limit: limit, end: seconds)
        checkEvents(written.events)
        guard written.writer.kept == UInt64(written.bytes.count),
            written.writer.sha256 == SHA256.hash(data: written.bytes).map({ String(format: "%02x", $0) }).joined()
        else { fatalError("cast-writer: kept and sha256 are not those of the bytes written") }
        if let cut = written.events.firstIndex(where: { $0.code == "m" && $0.text == AsciicastWriter.cutMarker }),
            written.events[cut...].contains(where: { $0.code == "o" })
        {
            fatalError("cast-writer: output after the cut")
        }
        TerminalReading.check(written.events.filter { $0.code == "o" }.map(\.text).joined())
        guard chunks.allSatisfy({ $0.0 == .standardOutput }) else { return }
        let whole = 16 << 20 as UInt64
        let apart = write(chunks, limit: whole, end: seconds).events.filter { $0.code == "o" }.map(\.text).joined()
        let together = write(
            [(.standardOutput, chunks.reduce(Data()) { $0 + $1.1 }, seconds)], limit: whole, end: seconds
        ).events.filter { $0.code == "o" }.map(\.text).joined()
        guard apart == together else { fatalError("cast-writer: output that differs as one chunk") }
    }

    struct Event {
        var time: Double
        var code: String
        var text: String
    }

    struct Written {
        var writer: AsciicastWriter
        var bytes: Data
        var events: [Event]
    }

    static func write(_ chunks: [(GuestOutputStream, Data, Double)], limit: UInt64, end: Double) -> Written {
        var writer = AsciicastWriter(start: Date(timeIntervalSince1970: 1), title: "sh", limit: limit)
        var bytes = writer.header()
        var lines: [Data] = []
        for (stream, data, seconds) in chunks {
            if let event = writer.output(data, from: stream, at: seconds) {
                lines.append(event)
            }
        }
        lines.append(writer.end("exit 0", at: end))
        for line in lines {
            bytes += line
        }
        let events = lines.reduce(Data(), +).split(separator: 0x0A).map { line -> Event in
            guard let array = try? JSONSerialization.jsonObject(with: Data(line)) as? [Any], array.count == 3,
                let time = array[0] as? Double, time >= 0, let code = array[1] as? String, code == "o" || code == "m",
                let text = array[2] as? String
            else { fatalError("cast-writer: an event that is not [time, o or m, text]") }
            return Event(time: time, code: code, text: text)
        }
        return Written(writer: writer, bytes: bytes, events: events)
    }

    static func checkEvents(_ events: [Event]) {
        guard events.last?.code == "m" else { fatalError("cast-writer: a cast that does not end with its marker") }
    }

    static func program(limit: UInt16 = 16383, _ chunks: [(Bool, String)]) -> [UInt8] {
        var program = FuzzProgram()
        program.integer(limit)
        for (stderr, text) in chunks {
            program.flag(stderr)
            program.byte(4)
            program.bytes(Array(text.utf8))
        }
        return program.bytes
    }

    // SGR colours, OSC 52 in both forms, a title, a DCS, the C1 openers, and output past a small limit.
    static var seeds: [FuzzSeed] {
        [
            FuzzSeed("sgr", program([(false, "\u{1B}[1;31mred\u{1B}[0m\n"), (true, "\u{1B}[33mwarn\u{1B}[0m\n")])),
            FuzzSeed("osc-52", program([(false, "\u{1B}]52;c;aGk=\u{7}x\u{9D}52;c;aGk=\u{9C}y\n")])),
            FuzzSeed("title", program([(false, "\u{1B}]0;title\u{1B}\\after\n"), (false, "\u{1B}]2;t\u{7}\n")])),
            FuzzSeed("dcs", program([(false, "\u{1B}Pq#0;2;0;0;0\u{1B}\\ok\n")])),
            FuzzSeed("c1", program([(false, "\u{90}dcs\u{9C}\u{98}sos\u{9C}\u{9E}pm\u{9C}\u{9F}apc\u{9C}ok\n")])),
            FuzzSeed("cut", program(limit: 63, [(false, String(repeating: "line\n", count: 40))])),
        ]
    }
}

// A terminal's reading of the cast's output as one stream, by the DEC parser's states as vt100.net draws them
// (ground, escape, escape intermediate, OSC string, and the DCS, SOS, PM and APC strings): CAN, SUB and the C1
// controls act anywhere, a string ends at ST, BEL ends an OSC as xterm takes it, and other C0 controls inside a
// string are ignored.
enum TerminalReading {
    enum State {
        case ground, escape, intermediate
        case osc(number: String, numbered: Bool)
    }

    static let droppedOpeners: Set<UInt32> = [0x90, 0x98, 0x9E, 0x9F]
    static let titles: Set<String> = ["0", "1", "2"]

    static func check(_ text: String) {
        var state = State.ground
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value == 0x18 || value == 0x1A {
                endOSC(&state)
                state = .ground
                continue
            }
            if value == 0x1B {
                endOSC(&state)
                state = .escape
                continue
            }
            if droppedOpeners.contains(value) {
                fatalError("cast-writer: a C1 DCS, SOS, PM or APC reaches the terminal")
            }
            if value == 0x9D {
                endOSC(&state)
                state = .osc(number: "", numbered: false)
                continue
            }
            if (0x80...0x9F).contains(value) {
                endOSC(&state)
                state = .ground
                continue
            }
            switch state {
            case .ground:
                continue
            case .escape:
                switch value {
                case 0x5D: state = .osc(number: "", numbered: false)
                case 0x50, 0x58, 0x5E, 0x5F: fatalError("cast-writer: an ESC-opened DCS, SOS, PM or APC")
                case 0x20...0x2F: state = .intermediate
                case 0x30...0x7E: state = .ground
                default: continue
                }
            case .intermediate:
                if (0x30...0x7E).contains(value) {
                    state = .ground
                }
            case .osc(let number, let numbered):
                if value == 0x07 {
                    endOSC(&state)
                    state = .ground
                } else if value < 0x20 {
                    continue
                } else if !numbered {
                    if value == 0x3B {
                        guard titles.contains(number) else { fatalError("cast-writer: OSC \(number) is no title") }
                        state = .osc(number: number, numbered: true)
                    } else {
                        state = .osc(number: number + String(scalar), numbered: false)
                    }
                }
            }
        }
        if text.unicodeScalars.last == "\u{1B}" {
            fatalError("cast-writer: the output ends in ESC")
        }
    }

    // An OSC that ends before its `;` names no title, which no terminal may get.
    static func endOSC(_ state: inout State) {
        if case .osc(let number, false) = state {
            fatalError("cast-writer: an OSC \(number) ended before its text")
        }
    }
}
