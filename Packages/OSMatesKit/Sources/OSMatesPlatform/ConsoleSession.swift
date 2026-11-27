import CoreGraphics

// Outside any GUI session, as over SSH, there is no session dictionary; another user's session may hold the screen.
public enum ConsoleSession {
    public static var isOnConsole: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?[kCGSessionOnConsoleKey] as? Bool ?? false
    }
}
