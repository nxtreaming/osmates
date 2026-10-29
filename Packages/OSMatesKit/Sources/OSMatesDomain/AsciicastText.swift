import Foundation

// Nothing a terminal acts on survives: every escape and control sequence goes (ADR-0107 point 12).
public struct AsciicastText: Hashable, Sendable {
    public enum Line: Hashable, Sendable {
        case text(String)
        // An `m` event, such as the program's exit.
        case marker(String)
    }

    public static let lineCutMark = "…"

    public var lines: [Line]
    // The reader kept only the cast's start, or the text passed its limit.
    public var isCut: Bool
    // Event lines that are not `[time, code, text]`.
    public var unreadable: Int

    public init(lines: [Line] = [], isCut: Bool = false, unreadable: Int = 0) {
        self.lines = lines
        self.isCut = isCut
        self.unreadable = unreadable
    }

    private struct Header: Decodable {
        var version: Int
    }

    private struct Event: Decodable {
        var code: String
        var text: String

        init(from decoder: any Decoder) throws {
            var container = try decoder.unkeyedContainer()
            _ = try container.decode(Double.self)
            code = try container.decode(String.self)
            text = try container.decode(String.self)
        }
    }

    // It parses the guest's bytes, so it has the fuzz target `cast-text` (ADR-0103).
    public static func render(_ cast: Data, isCut: Bool, limit: Int = 8 << 20, lineLimit: Int = 64 << 10) throws
        -> AsciicastText
    {
        var (rows, rest) = AuditLine.lines(of: cast)
        if rest != nil, !isCut {
            rows.append(rest ?? Data())
        }
        guard let first = rows.first, (try? JSONDecoder().decode(Header.self, from: first))?.version == 2 else {
            throw AsciicastTextError.notAVersion2Cast
        }
        var screen = Screen(limit: limit, lineLimit: lineLimit)
        var unreadable = 0
        for row in rows.dropFirst() where !screen.isFull {
            guard let event = try? JSONDecoder().decode(Event.self, from: row) else {
                unreadable += 1
                continue
            }
            switch event.code {
            case "o":
                for scalar in event.text.unicodeScalars where !screen.isFull {
                    screen.take(scalar)
                }
            case "m":
                screen.mark(GuestText.escaped(event.text))
            default:
                continue
            }
        }
        screen.finish()
        return AsciicastText(lines: screen.lines, isCut: isCut || screen.isFull, unreadable: unreadable)
    }
}

public enum AsciicastTextError: Error, Hashable, Sendable {
    case notAVersion2Cast
}

extension AsciicastTextError: HostTextConvertible {
    public var text: HostText {
        switch self {
        case .notAVersion2Cast: "The output is not an asciicast of version 2."
        }
    }
}

// The line a terminal draws, and where the parser is among the sequences it drops (ECMA-48 5.4, 5.6, 8.3).
private struct Screen {
    private enum State {
        case ground
        case escape
        // ESC and intermediates, up to a final character.
        case escapeIntermediate
        case controlSequence
        // OSC, DCS, SOS, PM and APC, up to ST, BEL, CAN or SUB.
        case string
        case stringEscape
    }

    let limit: Int
    let lineLimit: Int
    private(set) var lines: [AsciicastText.Line] = []
    private(set) var isFull = false
    private var state = State.ground
    private var line: [Unicode.Scalar] = []
    private var lineBytes = 0
    private var lineIsCut = false
    private var column = 0
    private var bytes = 0

    init(limit: Int, lineLimit: Int) {
        self.limit = limit
        self.lineLimit = lineLimit
    }

    private static let escape: Unicode.Scalar = "\u{1B}"
    private static let controlSequenceIntroducer: Unicode.Scalar = "\u{9B}"
    private static let stringTerminator: Unicode.Scalar = "\u{9C}"
    // OSC, DCS, SOS, PM and APC, in their C1 forms and as the character after ESC.
    private static let stringOpeners: Set<Unicode.Scalar> = ["\u{9D}", "\u{90}", "\u{98}", "\u{9E}", "\u{9F}"]
    private static let stringsAfterEscape: Set<Unicode.Scalar> = ["]", "P", "X", "^", "_"]
    private static let ends: Set<Unicode.Scalar> = ["\u{07}", "\u{18}", "\u{1A}", stringTerminator]

    mutating func take(_ scalar: Unicode.Scalar) {
        switch state {
        case .ground:
            ground(scalar)
        case .escape:
            if scalar == "[" {
                state = .controlSequence
            } else if Self.stringsAfterEscape.contains(scalar) {
                state = .string
            } else if (0x20...0x2F).contains(scalar.value) {
                state = .escapeIntermediate
            } else if scalar == Self.escape {
                state = .escape
            } else if (0x30...0x7E).contains(scalar.value) {
                state = .ground
            } else {
                state = .ground
                ground(scalar)
            }
        case .escapeIntermediate:
            if (0x30...0x7E).contains(scalar.value) {
                state = .ground
            } else if !(0x20...0x2F).contains(scalar.value) {
                state = .ground
                ground(scalar)
            }
        case .controlSequence:
            if (0x40...0x7E).contains(scalar.value) {
                state = .ground
            } else if !(0x20...0x3F).contains(scalar.value) {
                state = .ground
                ground(scalar)
            }
        case .string:
            if scalar == Self.escape {
                state = .stringEscape
            } else if Self.ends.contains(scalar) {
                state = .ground
            }
        case .stringEscape:
            state = .ground
            if scalar != "\\" {
                state = .escape
                take(scalar)
            }
        }
    }

    private mutating func ground(_ scalar: Unicode.Scalar) {
        switch scalar {
        case Self.escape:
            state = .escape
        case Self.controlSequenceIntroducer:
            state = .controlSequence
        case _ where Self.stringOpeners.contains(scalar):
            state = .string
        case "\n":
            endLine()
        case "\r":
            column = 0
        case "\u{08}":
            column = max(0, column - 1)
        case "\t":
            column = (column / 8 + 1) * 8
        case _ where GuestText.isControl(scalar):
            break
        case _ where GuestText.isHidden(scalar):
            for spelled in GuestText.spelled(scalar).unicodeScalars {
                put(spelled)
            }
        default:
            put(scalar)
        }
    }

    // At the column, over what is there; a column past the line's end pads it with spaces.
    private mutating func put(_ scalar: Unicode.Scalar) {
        let size = String(scalar).utf8.count
        let replaced = column < line.count ? String(line[column]).utf8.count : 0
        let padding = max(0, column - line.count)
        let grows = size - replaced + padding
        guard lineBytes + grows <= lineLimit else {
            lineIsCut = true
            return
        }
        guard bytes + lineBytes + grows <= limit else {
            isFull = true
            return
        }
        if padding > 0 {
            line += Array(repeating: " ", count: padding)
        }
        if column < line.count {
            line[column] = scalar
        } else {
            line.append(scalar)
        }
        lineBytes += grows
        column += 1
    }

    private mutating func endLine() {
        var text = ""
        text.unicodeScalars.append(contentsOf: line)
        if lineIsCut {
            text += AsciicastText.lineCutMark
        }
        lines.append(.text(text))
        bytes += lineBytes + 1
        line = []
        lineBytes = 0
        lineIsCut = false
        column = 0
    }

    mutating func mark(_ text: String) {
        if !line.isEmpty || lineIsCut {
            endLine()
        }
        guard bytes + text.utf8.count <= limit else {
            isFull = true
            return
        }
        lines.append(.marker(text))
        bytes += text.utf8.count + 1
        state = .ground
    }

    mutating func finish() {
        if !line.isEmpty || lineIsCut {
            endLine()
        }
    }
}
