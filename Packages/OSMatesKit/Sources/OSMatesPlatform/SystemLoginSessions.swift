import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Security

// The caller's security session, utmpx's latest boot record and the person's latest console login record, and the
// login job's record of the session it last ran in, in `folder` (ADR-0123 point 4).
public struct SystemLoginSessions: LoginSessions {
    private let folder: URL

    public static var defaultFolder: URL {
        URL.applicationSupportDirectory.appending(path: "OSMates", directoryHint: .isDirectory)
    }

    public init(folder: URL = Self.defaultFolder) {
        self.folder = folder
    }

    public var file: URL {
        folder.appending(path: StartAtLogin.record)
    }

    public func current() throws -> LoginSession {
        var session = SecuritySessionId(noSecuritySession)
        var attributes = SessionAttributeBits()
        let status = SessionGetInfo(callerSecuritySession, &session, &attributes)
        guard status == errSecSuccess else {
            throw LoginSessionError.unreadable(
                "the security session: \(SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)")")
        }
        let records = Self.records(of: Self.userName())
        return LoginSession(session: session, booted: records.booted, loggedIn: records.loggedIn)
    }

    public func recorded() -> LoginSession? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(LoginSession.self, from: data)
    }

    public func record(_ session: LoginSession) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(session).write(to: file, options: .atomic)
    }

    private static func userName() -> String? {
        guard let entry = getpwuid(getuid()), let name = entry.pointee.pw_name else { return nil }
        return String(cString: name)
    }

    // getutxent(3): the newest BOOT_TIME entry, and the newest USER_PROCESS entry of `user` on the console.
    static func records(of user: String?) -> (booted: Date?, loggedIn: Date?) {
        var booted: Date?
        var loggedIn: Date?
        setutxent()
        defer { endutxent() }
        while let entry = getutxent() {
            let date = Date(timeIntervalSince1970: Double(entry.pointee.ut_tv.tv_sec))
                .addingTimeInterval(Double(entry.pointee.ut_tv.tv_usec) / 1_000_000)
            switch Int32(entry.pointee.ut_type) {
            case BOOT_TIME:
                booted = max(booted ?? date, date)
            case USER_PROCESS where text(entry.pointee.ut_line) == "console" && text(entry.pointee.ut_user) == user:
                loggedIn = max(loggedIn ?? date, date)
            default:
                break
            }
        }
        return (booted, loggedIn)
    }

    private static func text<Field>(_ field: Field) -> String {
        withUnsafeBytes(of: field) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

public enum LoginSessionError: Error, Hashable, Sendable, CustomStringConvertible {
    case unreadable(String)

    public var description: String {
        switch self {
        case .unreadable(let what): "\(what) cannot be read"
        }
    }
}
