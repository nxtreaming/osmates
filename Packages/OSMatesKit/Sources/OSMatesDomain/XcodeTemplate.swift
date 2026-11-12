import Foundation

// An Xcode of the Mac's, as the template for Xcode work found it before copying it whole (ADR-0179).
public struct XcodeApp: Codable, Hashable, Sendable {
    // The app on the Mac, as an absolute path.
    public var path: String
    // CFBundleShortVersionString and ProductBuildVersion of its version.plist, such as 27.1 and 27A9275.
    public var version: String
    public var build: String

    public init(path: String, version: String, build: String) {
        self.path = path
        self.version = version
        self.build = build
    }

    public var spoken: String {
        "Xcode \(version) (\(build))"
    }
}

// Which Xcode the template for Xcode work copies, and the person's agreement to Xcode's license, which the guest's
// first launch agrees to in the machine (ADR-0179).
public struct XcodeRequest: Codable, Hashable, Sendable {
    public static let defaultApp = URL(filePath: "/Applications/Xcode.app", directoryHint: .isDirectory)

    public var app: URL
    public var agreesToLicense: Bool

    public init(app: URL = Self.defaultApp, agreesToLicense: Bool = false) {
        self.app = app
        self.agreesToLicense = agreesToLicense
    }

    // Without a slash at its end, as a share's folder and the Mac name it.
    public var path: String {
        var path = app.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }
}

// The boot after a macOS set-up that copies the Mac's Xcode in through a read-only share, runs its first launch,
// downloads the iOS Simulator and keeps the screen on, as root unless a step says the account (ADR-0179).
public enum XcodeSetUp {
    public static let shareName = "Xcode"
    public static let guestApp = "/Applications/Xcode.app"
    public static let platforms = ["iOS"]
    static let xcodebuild = guestApp + "/Contents/Developer/usr/bin/xcodebuild"

    public static let copyLimit = GuestCommand.maximumTimeout
    public static let firstLaunchLimit = Duration.seconds(20 * 60)
    public static let downloadLimit = GuestCommand.maximumTimeout
    public static let quickLimit = Duration.seconds(60)

    // Read-only, with no events: nothing in the guest writes there, and the Mac's changes to it mean nothing to it.
    public static func share(of app: XcodeApp) -> SharedFolder {
        SharedFolder(name: shareName, folder: URL(filePath: app.path), readOnly: true, events: false)
    }

    public struct Step: Hashable, Sendable {
        public var shown: CreationStep
        // What a failure names, such as "Xcode's first launch".
        public var name: String
        public var command: GuestCommand

        public init(shown: CreationStep, name: String, command: GuestCommand) {
            self.shown = shown
            self.name = name
            self.command = command
        }
    }

    // Each step can run again after a Resume: the copy is skipped once the app's version.plist matches, and the rest
    // set what is set already. The account and paths go in as arguments, never into a script.
    public static func steps(user: String, source: String) throws -> [Step] {
        try GuestUserName.validate(user)
        let screen = { (command: GuestCommand) in
            Step(shown: .settingUpXcode, name: "Keeping the screen on", command: command)
        }
        var steps = [
            Step(
                shown: .copyingXcode, name: "Copying Xcode",
                command: GuestCommand(["/bin/sh", "-c", copyScript, "sh", source, guestApp], timeout: copyLimit)),
            Step(
                shown: .settingUpXcode, name: "xcode-select",
                command: GuestCommand(
                    ["/usr/bin/xcode-select", "--switch", guestApp + "/Contents/Developer"], timeout: quickLimit)),
            Step(
                shown: .settingUpXcode, name: "Xcode's first launch",
                command: GuestCommand([xcodebuild, "-runFirstLaunch"], timeout: firstLaunchLimit)),
            Step(
                shown: .settingUpXcode, name: "Xcode's first launch check",
                command: GuestCommand([xcodebuild, "-checkFirstLaunchStatus"], timeout: quickLimit)),
            Step(
                shown: .settingUpXcode, name: "DevToolsSecurity",
                command: GuestCommand(["/usr/sbin/DevToolsSecurity", "-enable"], timeout: quickLimit)),
            Step(
                shown: .settingUpXcode, name: "The automatic login check",
                command: GuestCommand(["/bin/sh", "-c", automaticLoginScript, "sh", user], timeout: quickLimit)),
        ]
        steps += SandboxScreen.machineCommands(for: .macOS).map(screen)
        steps += try SandboxScreen.accountCommands(for: .macOS, user: user).map(screen)
        steps += platforms.map { platform in
            Step(
                shown: .downloadingSimulator, name: "The \(platform) Simulator's download",
                command: GuestCommand(
                    ["/bin/sh", "-c", accountScript, "sh", user, xcodebuild, "-downloadPlatform", platform],
                    timeout: downloadLimit))
        }
        steps.append(
            Step(
                shown: .downloadingSimulator, name: "The Simulator's devices",
                command: GuestCommand(
                    [
                        "/bin/sh", "-c", accountScript, "sh", user, "/usr/bin/xcrun", "simctl", "list", "devices",
                        "available",
                    ],
                    timeout: quickLimit)))
        return steps
    }

    // A cut copy never looks whole: ditto writes beside the app, which a later run removes, and the app takes its
    // place once ditto finished.
    static let copyScript = """
        set -eu
        source=${1%/}
        target=${2%/}
        [ -f "$source/Contents/version.plist" ] || { echo "the share shows no Xcode at $source" >&2; exit 1; }
        if [ -d "$target" ] && /usr/bin/cmp -s "$source/Contents/version.plist" "$target/Contents/version.plist"; then
            exit 0
        fi
        /bin/rm -rf "$target.partial"
        /usr/bin/ditto --hfsCompression "$source" "$target.partial"
        /bin/rm -rf "$target"
        /bin/mv "$target.partial" "$target"
        """

    // Provisioning turned automatic login on (ADR-0080); unattended tests need it in every machine made from this one.
    static let automaticLoginScript = """
        said=$(/usr/sbin/sysadminctl -autologin status 2>&1)
        printf '%s\\n' "$said" | /usr/bin/grep -qw -e "$1" && exit 0
        printf 'macOS does not sign %s in by itself: %s\\n' "$1" "$said" >&2
        exit 1
        """

    // As the account, in its login session, where CoreSimulator's service runs, with its own home.
    static let accountScript = """
        user=$1
        shift
        exec /bin/launchctl asuser "$(/usr/bin/id -u "$user")" /usr/bin/sudo -H -u "$user" "$@"
        """
}
