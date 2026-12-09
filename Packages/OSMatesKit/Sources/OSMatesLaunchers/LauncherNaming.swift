import CryptoKit
import Foundation
import OSMatesDomain

// A launcher's bundle identifier, file name and folder in Applications (ADR-0249 point 12). No guest text is in the
// identifier, and a file name is never a code. OSMatesDomain's LauncherNaming has the same rules and takes its place
// once both are in one branch.
public enum LauncherNaming {
    static let maximumLength = 64

    public static func bundleIdentifier(machine: VirtualMachineID, app: String) -> String {
        var bytes = Data(machine.description.utf8)
        bytes.append(0)
        bytes.append(contentsOf: app.utf8)
        let hex = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return LauncherStore.identifierPrefix + hex.prefix(32)
    }

    // " 2", " 3" after a name another launcher of the machine has, compared without case.
    public static func fileName(appName: String, taken: Set<String>) -> String {
        let base = cleaned(appName)
        let lowered = Set(taken.map { $0.lowercased() })
        guard lowered.contains(base.lowercased()) else { return base }
        var number = 2
        while true {
            let suffix = " \(number)"
            let candidate = String(base.prefix(maximumLength - suffix.count)) + suffix
            if !lowered.contains(candidate.lowercased()) { return candidate }
            number += 1
        }
    }

    public static func folderName(machineName: String) -> String {
        cleaned(machineName)
    }

    static func cleaned(_ name: String) -> String {
        var text = String(
            String.UnicodeScalarView(
                name.unicodeScalars.filter { $0 != "/" && $0 != ":" && !CharacterSet.controlCharacters.contains($0) }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasPrefix(".") {
            text.removeFirst()
        }
        text = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maximumLength))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "App" : text
    }
}
