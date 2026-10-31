import Foundation

public enum MacOSDownloadWording {
    public static func sentences(in text: String) -> [String] {
        text.components(separatedBy: ". ").filter {
            $0.localizedCaseInsensitiveContains("macos") && $0.localizedCaseInsensitiveContains("download")
        }
    }

    public static func givesASize(_ sentence: String) -> Bool {
        sentence.contains(/\d[\d.,]*\s?(?:[GMT]i?B|(?:giga|mega|tera)bytes?)\b/.ignoresCase())
    }
}
