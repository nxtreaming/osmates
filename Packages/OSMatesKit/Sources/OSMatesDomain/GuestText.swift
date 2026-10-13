import Foundation

// Text from the untrusted guest, as the host shows it.
public enum GuestText {
    public static let maximumLength = 1024

    // Control characters become spaces, and it ends within `maximumLength` bytes of UTF-8.
    public static func printable(_ text: String) -> String {
        var result = ""
        for character in text {
            let shown: Character =
                character.unicodeScalars.contains { $0.properties.generalCategory == .control } ? " " : character
            guard result.utf8.count + shown.utf8.count <= maximumLength else { break }
            result.append(shown)
        }
        return result
    }
}
