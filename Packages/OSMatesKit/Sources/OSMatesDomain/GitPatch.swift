import Foundation

// A patch in git's format, as `git diff --full-index --binary` writes it, made from bytes: the host never runs git on
// what the guest wrote (ADR-0082 point 9).
public enum GitFileMode: String, Codable, Hashable, Sendable {
    case regular = "100644"
    case executable = "100755"
    case link = "120000"
}

public struct GitPatchSide: Sendable {
    public var mode: GitFileMode
    // A link's are its target.
    public var content: [UInt8]
    // The blob's full object name in the repository's format.
    public var name: String

    public init(mode: GitFileMode, content: [UInt8], name: String) {
        self.mode = mode
        self.content = content
        self.name = name
    }
}

// One path's change; a side that is nil does not exist.
public struct GitPatchFile: Sendable {
    public var path: String
    public var old: GitPatchSide?
    public var new: GitPatchSide?

    public init(path: String, old: GitPatchSide?, new: GitPatchSide?) {
        self.path = path
        self.old = old
        self.new = new
    }
}

public enum GitPatch {
    // git's buffer_is_binary: a NUL in the first 8000 bytes.
    public static let binaryProbe = 8000

    // The patch of one path. A link that becomes a file, or a file that becomes a link, is a deletion and an addition,
    // as git writes it.
    public static func section(_ file: GitPatchFile, format: GitObjectFormat) throws -> [UInt8] {
        if let old = file.old, let new = file.new, (old.mode == .link) != (new.mode == .link) {
            return try section(GitPatchFile(path: file.path, old: old, new: nil), format: format)
                + section(GitPatchFile(path: file.path, old: nil, new: new), format: format)
        }
        var text: [UInt8] = []
        let a = quoted("a/" + file.path)
        let b = quoted("b/" + file.path)
        text += ascii("diff --git ") + a + ascii(" ") + b + newline
        let oldName = file.old?.name ?? format.nullName
        let newName = file.new?.name ?? format.nullName
        switch (file.old, file.new) {
        case (nil, let new?):
            text += ascii("new file mode \(new.mode.rawValue)\nindex \(oldName)..\(newName)\n")
        case (let old?, nil):
            text += ascii("deleted file mode \(old.mode.rawValue)\nindex \(oldName)..\(newName)\n")
        case (let old?, let new?):
            if old.mode != new.mode {
                text += ascii("old mode \(old.mode.rawValue)\nnew mode \(new.mode.rawValue)\n")
                if old.name != new.name {
                    text += ascii("index \(oldName)..\(newName)\n")
                }
            } else if old.name != new.name {
                text += ascii("index \(oldName)..\(newName) \(old.mode.rawValue)\n")
            }
        case (nil, nil):
            return []
        }
        let oldContent = file.old?.content ?? []
        let newContent = file.new?.content ?? []
        guard oldName != newName, !(oldContent.isEmpty && newContent.isEmpty) else { return text }
        if isBinary(oldContent) || isBinary(newContent) {
            text += ascii("GIT binary patch\n")
            text += try literal(newContent)
            text += try literal(oldContent)
            return text
        }
        text += label("--- ", file.old == nil ? ascii("/dev/null") : a)
        text += label("+++ ", file.new == nil ? ascii("/dev/null") : b)
        let old = LineDiff.Lines(oldContent)
        let new = LineDiff.Lines(newContent)
        for hunk in LineDiff.hunks(old, new) {
            text += ascii("@@ -\(range(hunk.oldStart, hunk.oldCount)) +\(range(hunk.newStart, hunk.newCount)) @@\n")
            for line in hunk.lines {
                switch line {
                case .context(let index, _): text += emit(" ", old, index)
                case .removed(let index): text += emit("-", old, index)
                case .added(let index): text += emit("+", new, index)
                }
            }
        }
        return text
    }

    public static func isBinary(_ content: [UInt8]) -> Bool {
        content.prefix(binaryProbe).contains(0)
    }

    // zlib's stream (RFC 1950), which a literal holds: its header, the data in DEFLATE (RFC 1951), which Foundation's
    // zlib writes without header and checksum, and the data's Adler-32.
    public static func zlib(_ data: [UInt8]) throws -> [UInt8] {
        let checksum = adler32(data)
        // Nothing deflates to one final block that only ends, as zlib writes it.
        let deflated = data.isEmpty ? Data([0x03, 0x00]) : try (Data(data) as NSData).compressed(using: .zlib) as Data
        return [0x78, 0x9C] + Array(deflated)
            + [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: checksum >> UInt32($0)) }
    }

    public static func adler32(_ data: [UInt8]) -> UInt32 {
        var a: UInt32 = 1
        var b: UInt32 = 0
        var index = 0
        // 5552 bytes keep the sums inside 32 bits before the modulo, as zlib's NMAX.
        while index < data.count {
            let end = min(index + 5552, data.count)
            for byte in data[index..<end] {
                a &+= UInt32(byte)
                b &+= a
            }
            a %= 65521
            b %= 65521
            index = end
        }
        return b << 16 | a
    }

    private static func literal(_ content: [UInt8]) throws -> [UInt8] {
        ascii("literal \(content.count)\n") + Base85.lines(try zlib(content)) + newline
    }

    // A count of 1 is left out, and an empty side names the line before it, as git writes them.
    private static func range(_ start: Int, _ count: Int) -> String {
        switch count {
        case 0: "\(start),0"
        case 1: "\(start + 1)"
        default: "\(start + 1),\(count)"
        }
    }

    private static func emit(_ marker: Character, _ lines: LineDiff.Lines, _ index: Int) -> [UInt8] {
        var text = ascii(String(marker)) + lines[index]
        if lines[index].last != UInt8(ascii: "\n") {
            text += newline + ascii("\\ No newline at end of file\n")
        }
        return text
    }

    // git ends a --- or +++ line whose name holds a space with a tab.
    private static func label(_ marker: String, _ name: [UInt8]) -> [UInt8] {
        ascii(marker) + name + (name.contains(UInt8(ascii: " ")) ? [UInt8(ascii: "\t")] : []) + newline
    }

    // quote_c_style as `core.quotePath` has it by default: a name with a quote, a backslash, a control character or a
    // byte past ASCII is quoted, with octal escapes for the bytes that have no letter.
    public static func quoted(_ name: String) -> [UInt8] {
        guard needsQuotes(name) else { return Array(name.utf8) }
        var text: [UInt8] = [UInt8(ascii: "\"")]
        for byte in name.utf8 {
            switch byte {
            case 0x07: text += ascii("\\a")
            case 0x08: text += ascii("\\b")
            case 0x09: text += ascii("\\t")
            case 0x0A: text += ascii("\\n")
            case 0x0B: text += ascii("\\v")
            case 0x0C: text += ascii("\\f")
            case 0x0D: text += ascii("\\r")
            case UInt8(ascii: "\""): text += ascii("\\\"")
            case UInt8(ascii: "\\"): text += ascii("\\\\")
            case 0..<0x20, 0x7F...:
                text += ascii("\\" + String(byte >> 6) + String((byte >> 3) & 7) + String(byte & 7))
            default: text.append(byte)
            }
        }
        return text + [UInt8(ascii: "\"")]
    }

    static func needsQuotes(_ name: String) -> Bool {
        name.utf8.contains { $0 < 0x20 || $0 >= 0x7F || $0 == UInt8(ascii: "\"") || $0 == UInt8(ascii: "\\") }
    }

    private static let newline = [UInt8(ascii: "\n")]

    private static func ascii(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }
}
