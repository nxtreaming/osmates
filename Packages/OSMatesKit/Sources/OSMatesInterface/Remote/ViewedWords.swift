import Foundation

// The machine's window and the menu bar extra say who views a machine from a paired Mac or a browser (ADR-0174).
public enum ViewedWords {
    public static let symbolName = "eye"

    // Each device once, in the order its first view opened; nil while none views.
    public static func viewed(by viewers: [String]) -> String? {
        var names: [String] = []
        for name in viewers where !names.contains(name) {
            names.append(name)
        }
        guard !names.isEmpty else { return nil }
        let list = names.map { "“\($0)”" }.formatted(.list(type: .and))
        return String(localized: "Viewed from \(list)", bundle: .module)
    }

    public static var help: String {
        String(
            localized: "Another of your devices shows this machine’s screen and can use its keyboard and pointer.",
            bundle: .module)
    }
}
