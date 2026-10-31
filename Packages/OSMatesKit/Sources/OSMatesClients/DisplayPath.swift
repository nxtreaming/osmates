import Foundation

// A path as the person reads it, with `~` for the home a component plans for, which may be a test's.
public enum DisplayPath {
    public static func bare(_ url: URL) -> String {
        var path = url.standardizedFileURL.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    public static func abbreviated(_ url: URL, home: URL) -> String {
        let path = bare(url)
        let base = bare(home)
        if path == base { return "~" }
        return path.hasPrefix(base + "/") ? "~" + path.dropFirst(base.count) : path
    }
}
