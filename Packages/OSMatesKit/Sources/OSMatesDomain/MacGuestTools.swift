import Foundation

// The app's MacGuestTools folder as macOS guests see it (ADR-0019), and what a creation's set-up runs (ADR-0080).
public enum MacGuestTools {
    public static let mountPoint = "/Volumes/My Shared Files"
    public static let package = "\(mountPoint)/OSMates Agent.pkg"
    public static let agent = "\(mountPoint)/osmates-agent"

    // Fixed, with nothing secret, and typeable on the US layout of the first login.
    public static let setUpCommand = "'\(agent)' setup && exit\n"

    // sudo reads the password from the set-up agent's input, with no prompt and no cached credentials.
    public static let installArguments = [
        "/usr/bin/sudo", "-S", "-k", "-p", "", "/usr/sbin/installer", "-pkg", package, "-target", "/",
    ]
}
