import CryptoKit
import Foundation

// A launcher osmatesd wrote for one app of a machine (ADR-0249 point 12).
public struct LauncherRecord: Codable, Hashable, Sendable {
    public var app: String
    public var name: String
    // The bundle's file name in the machine's folder.
    public var file: String
    public var identifier: String
    public var codeDirectoryHash: String
    public var build: String
    public var icon: String

    public init(
        app: String, name: String, file: String, identifier: String, codeDirectoryHash: String, build: String,
        icon: String
    ) {
        self.app = app
        self.name = name
        self.file = file
        self.identifier = identifier
        self.codeDirectoryHash = codeDirectoryHash
        self.build = build
        self.icon = icon
    }
}

// The names of a launcher's bundle: an identifier with no guest text in it, and a file name people read that is never
// a code (ADR-0249 point 12).
public enum LauncherNaming {
    public static let identifierPrefix = "com.osmates.OSMates.App."
    public static let maximumCharacters = 64
    // APFS takes 255 bytes a name, which leaves room for a number and ".app".
    public static let maximumBytes = 240
    public static let fallbackName = "App"

    // The prefix and the first 32 hexadecimal digits of the SHA-256 of the machine's identifier, a 0 byte and the
    // app's id.
    public static func bundleIdentifier(machine: VirtualMachineID, app: String) -> String {
        var hash = SHA256()
        hash.update(data: Data(machine.description.utf8))
        hash.update(data: Data([0]))
        hash.update(data: Data(app.utf8))
        return identifierPrefix + String(hash.finalize().hexText.prefix(32))
    }

    // The app's name as a file name, with " 2", " 3" and on after it while another of `taken` has it, compared
    // without case as the Mac's volumes compare names.
    public static func fileName(appName: String, taken: Set<String>) -> String {
        numbered(cleaned(appName), taken: taken)
    }

    // The machine's name as the folder of its launchers.
    public static func folderName(machineName: String) -> String {
        cleaned(machineName)
    }

    // The folder, numbered as file names are while another machine's launchers are in `taken`.
    public static func folderName(machineName: String, taken: Set<String>) -> String {
        numbered(cleaned(machineName), taken: taken)
    }

    // True for the machine's folder or one of its numbered forms.
    public static func isFolder(_ folder: String, ofMachineNamed name: String) -> Bool {
        let base = cleaned(name)
        guard folder != base else { return true }
        guard let space = folder.lastIndex(of: " "), let number = Int(folder[folder.index(after: space)...]),
            number >= 2
        else { return false }
        return numbered(base, number) == folder
    }

    // A name osmatesd could have written: its own cleaned form, with no "..".
    public static func isClean(_ name: String) -> Bool {
        cleaned(name) == name && !name.contains("..")
    }

    // Without slashes, colons, control and hidden characters or a leading dot, with runs of dots made one, trimmed,
    // and cut; "App" when nothing is left.
    public static func cleaned(_ name: String) -> String {
        var kept = String.UnicodeScalarView()
        kept.append(
            contentsOf: name.unicodeScalars.filter { scalar in
                scalar != "/" && scalar != ":" && !GuestText.isControl(scalar) && !GuestText.isHidden(scalar)
                    && ![.lineSeparator, .paragraphSeparator].contains(scalar.properties.generalCategory)
            })
        var text = String(kept)
        while text.contains("..") {
            text = text.replacingOccurrences(of: "..", with: ".")
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasPrefix(".") {
            text = String(text.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        text = cut(text, characters: maximumCharacters, bytes: maximumBytes)
        return text.isEmpty ? fallbackName : text
    }

    private static func numbered(_ base: String, taken: Set<String>) -> String {
        let used = Set(taken.map(folded))
        guard used.contains(folded(base)) else { return base }
        var number = 2
        while used.contains(folded(numbered(base, number))) {
            number += 1
        }
        return numbered(base, number)
    }

    private static func numbered(_ base: String, _ number: Int) -> String {
        let suffix = " \(number)"
        let cutBase = cut(base, characters: maximumCharacters - suffix.count, bytes: maximumBytes - suffix.utf8.count)
        return (cutBase.isEmpty ? fallbackName : cutBase) + suffix
    }

    private static func cut(_ text: String, characters: Int, bytes: Int) -> String {
        var result = ""
        for character in text.prefix(characters) {
            guard result.utf8.count + character.utf8.count <= bytes else { break }
            result.append(character)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func folded(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil)
    }
}
