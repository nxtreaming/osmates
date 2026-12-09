import CryptoKit
import Foundation

// An app of the guest's Start menu (ADR-0249 point 5).
public struct GuestApp: Codable, Hashable, Sendable {
    // Its parsing name in the apps folder, which `apps/open` and `apps/icon` take.
    public var id: String
    public var name: String
    // The SHA-256 of its icon's pixels, in hexadecimal.
    public var icon: String

    public init(id: String, name: String, icon: String) {
        self.id = id
        self.name = name
        self.icon = icon
    }

    public static let maximumIDUnits = 512
    public static let maximumNameUnits = 128

    // The form `apps/open` and `apps/icon` take, which the host checks before it asks.
    public static func isID(_ id: String) -> Bool {
        (1...maximumIDUnits).contains(id.utf16.count)
    }
}

public struct GuestAppList: Codable, Hashable, Sendable {
    public var digest: String
    public var apps: [GuestApp]

    public init(digest: String, apps: [GuestApp]) {
        self.digest = digest
        self.apps = apps
    }

    public static let maximumApps = 512

    // Digests and icon hashes are SHA-256 in lowercase hexadecimal, as the agent writes them.
    public static func isHash(_ text: String) -> Bool {
        text.isASCIIHex(count: 64, allowingUppercase: false)
    }

    // ADR-0249 point 6.
    public func validate() throws(GuestAppListError) {
        guard apps.count <= Self.maximumApps else {
            throw .invalid("\(apps.count) apps, more than \(Self.maximumApps)")
        }
        guard Self.isHash(digest) else { throw .invalid("a digest that is not SHA-256") }
        // By UTF-16 units, as Windows compares ids: a String equals one canonically equivalent to it.
        var ids: Set<[UInt16]> = []
        for app in apps {
            guard GuestApp.isID(app.id) else { throw .invalid("an app id of \(app.id.utf16.count) units") }
            guard ids.insert(Array(app.id.utf16)).inserted else { throw .invalid("one app id twice") }
            guard app.name.utf16.count <= GuestApp.maximumNameUnits else {
                throw .invalid("an app name of \(app.name.utf16.count) units")
            }
            guard Self.isHash(app.icon) else { throw .invalid("an icon hash that is not SHA-256") }
        }
    }
}

// An app's icon: premultiplied BGRA, top row first.
public struct GuestAppIcon: Hashable, Sendable {
    public var width: Int
    public var height: Int
    public var hash: String
    public var pixels: Data

    public init(width: Int, height: Int, hash: String, pixels: Data) {
        self.width = width
        self.height = height
        self.hash = hash
        self.pixels = pixels
    }

    // The side `apps/icon` asks for, and the only one it takes.
    public static let side = 256

    // The hash is the pixels' own, so a hash names the same pixels wherever the host keeps them.
    public func validate() throws(GuestAppListError) {
        guard width == Self.side, height == Self.side else {
            throw .invalid("an icon of \(width) x \(height) pixels, not \(Self.side) x \(Self.side)")
        }
        guard pixels.count == width * height * 4 else {
            throw .invalid("an icon of \(pixels.count) bytes for \(width) x \(height) pixels")
        }
        guard GuestAppList.isHash(hash), SHA256.hash(data: pixels).hexText == hash else {
            throw .invalid("an icon whose hash is not its pixels' SHA-256")
        }
    }
}

public enum GuestAppListError: Error, CustomStringConvertible {
    case invalid(String)

    public var description: String {
        switch self {
        case .invalid(let what): "The agent named \(what)."
        }
    }
}
