import Darwin
import Foundation
import Synchronization

// The login shells /etc/shells lists, which the walk to an agent's client passes as it passes macOS, so a client that
// runs commands through a Homebrew shell stays the client (ADR-0143). Read at each walk: a running process's executable
// is its resolved path, which an upgrade moves, and the person may list a shell while osmatesd runs.
public enum LoginShells {
    // getusershell(3) keeps one cursor for the process.
    private static let reading = Mutex(())

    public static func read() -> Set<String> {
        let listed = reading.withLock { _ in
            setusershell()
            defer { endusershell() }
            var listed: [String] = []
            while let entry = getusershell() {
                listed.append(String(cString: entry))
            }
            return listed
        }
        return resolved(listed)
    }

    static func resolved(_ listed: [String]) -> Set<String> {
        var shells = Set<String>()
        for path in listed where path.hasPrefix("/") {
            shells.insert(path)
            if let real = realpath(path, nil) {
                shells.insert(String(cString: real))
                free(real)
            }
        }
        return shells
    }
}
