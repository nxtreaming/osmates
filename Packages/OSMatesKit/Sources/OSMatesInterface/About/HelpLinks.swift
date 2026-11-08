import Foundation

// What Help > OSMates Help opens, in the app and in each machine's window: the guide osmates.com publishes from
// docs/guide (ADR-0092).
public enum HelpLinks {
    public static let guide = URL(string: "https://osmates.com/docs") ?? URL(filePath: "/")
}
