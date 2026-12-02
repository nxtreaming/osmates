import Foundation

// Help > OSMates Help, in the app and in each machine's window: the guide osmates.com publishes from osmates/docs.
public enum HelpLinks {
    public static let guide = URL(string: "https://osmates.com/docs") ?? URL(filePath: "/")
}
