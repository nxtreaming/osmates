import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// Each on a clone of the macOS base, as its account (ADR-0127).
extension IntegrationTests.ReleaseInstall {
    static let homebrewPackage = IntegrationEnvironment.setting("OSMATES_HOMEBREW_PKG").map { URL(filePath: $0) }
    static let command = "\(installed)/Contents/Helpers/osmates"
    static let madeFile = [
        "# OSMates made this file; Settings > Command Line removes these two lines and it.",
        #"case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) export PATH="$PATH:$HOME/.local/bin" ;; esac"#,
    ]
    static let brewEnvironment = "HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1"

    // From an account with neither ~/.zprofile nor ~/.local, as a new Mac has it.
    @Test(
        .enabled(
            if: IntegrationEnvironment.setting("OSMATES_RELEASE_DMG") != nil && MacOSBase.Settings.current.base != nil,
            "Set OSMATES_RELEASE_DMG, OSMATES_MACOS_BASE and OSMATES_MACOS_IPSW."),
        .timeLimit(.minutes(60)))
    func putsOsmatesOnThePath() async throws {
        let environment = try #require(environment)
        let dmg = try #require(Self.dmg)
        let name = "it-path-\(UUID().uuidString.prefix(8).lowercased())"
        defer { environment.remove(name) }
        let guest = try await Self.clonesTheBase(as: name, in: environment)
        let home = guest.home
        print("The base's account before the test: \(try guest.movesAside(["\(home)/.zprofile", "\(home)/.local"]))")
        try await guest.installsAndRegisters(dmg)
        let version = try guest.version()

        let before = try guest.loginShell("command -v osmates")
        #expect(before.status != 0, "osmates was on the PATH before the switches: \(before.output)")

        try await guest.opensCommandLineSettings()
        let link = "\(home)/.local/bin/osmates"
        var target: String?
        try guest.screen.clickSwitch(inRowOf: "osmates in Terminal")
        #expect(
            try await environment.eventually(timeout: .seconds(20)) {
                target = try guest.target(of: link)
                return target == Self.command
            }, "the link: \(target ?? "none")")
        // The PATH switch moves down once the link's note asks for it.
        #expect(
            try await guest.screen.shows(timeout: .seconds(10)) { $0.contains { $0.text.hasPrefix("Turn on Add") } },
            "the link's note: \(guest.screen.textOrError())")
        try guest.screen.clickSwitch(inRowOf: "Add ~/.local/bin to the PATH")
        var zprofile = ""
        #expect(
            try await environment.eventually(timeout: .seconds(20)) {
                zprofile = try guest.root("cat \(home)/.zprofile 2>&1 || true")
                return zprofile == Self.madeFile.joined(separator: "\n")
            }, "~/.zprofile: \(zprofile)")
        try await guest.screen.key("cmd+w", to: "OSMates")

        try await guest.screen.opensTerminal(user: guest.user)
        try await guest.screen.type("osmates --version; osmates status\n", to: "Terminal")
        #expect(
            try await guest.screen.shows(timeout: .seconds(20)) { lines in
                lines.contains { $0.text.contains("osmatesd \(version), pid") }
                    && lines.contains { $0.text.trimmingCharacters(in: .whitespaces) == version }
            }, "a new Terminal window: \(guest.screen.textOrError())")

        try guest.root("pkill -x OSMates; pkill -x Terminal; true")
        let moved = "\(home)/Applications/OSMates.app"
        try guest.root(
            "mkdir -p \(home)/Applications && chown \(guest.user):staff \(home)/Applications"
                + " && mv \(Self.installed) \(home)/Applications/")
        let gone = try guest.loginShell("osmates --version")
        #expect(gone.status == 127 && gone.output.contains("command not found"), "after the move: \(gone)")
        try guest.asUser("open \(moved)")
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                target = try guest.target(of: link)
                return target == "\(moved)/Contents/Helpers/osmates"
            }, "the link after the moved app opened: \(target ?? "none")")
        let back = try guest.loginShell("osmates --version; osmates status")
        #expect(
            back.status == 0 && back.output.contains(version) && back.output.contains("osmatesd \(version), pid"),
            "osmates after the moved app opened: \(back)")

        try await guest.opensCommandLineSettings()
        try guest.screen.clickSwitch(inRowOf: "osmates in Terminal")
        #expect(
            try await environment.eventually(timeout: .seconds(20)) { try guest.target(of: link) == nil },
            "the link stayed")
        try await Task.sleep(for: .seconds(2))
        try guest.screen.clickSwitch(inRowOf: "Add ~/.local/bin to the PATH")
        var left = ""
        #expect(
            try await environment.eventually(timeout: .seconds(20)) {
                left = try guest.root("ls -la \(link) \(home)/.zprofile 2>/dev/null || true")
                return left.isEmpty
            }, "both switches off left: \(left)")
    }

    // A local tap: Homebrew loads casks only from a tap, since the public tap is not available.
    @Test(
        .enabled(
            if: IntegrationEnvironment.setting("OSMATES_RELEASE_DMG") != nil && MacOSBase.Settings.current.base != nil
                && IntegrationEnvironment.setting("OSMATES_HOMEBREW_PKG") != nil,
            "Set OSMATES_RELEASE_DMG, OSMATES_HOMEBREW_PKG, OSMATES_MACOS_BASE and OSMATES_MACOS_IPSW."),
        .timeLimit(.minutes(60)))
    func installsWithHomebrew() async throws {
        let environment = try #require(environment)
        let (dmg, package) = (try #require(Self.dmg), try #require(Self.homebrewPackage))
        let name = "it-brew-\(UUID().uuidString.prefix(8).lowercased())"
        defer { environment.remove(name) }
        let guest = try await Self.clonesTheBase(as: name, in: environment)
        let home = guest.home

        let pkg = "\(home)/Downloads/\(package.lastPathComponent)"
        try environment.run(environment.cli, "vm", "copy", package.path, "\(name):\(pkg)")
        try guest.root("installer -pkg '\(pkg)' -target / >/dev/null")
        let brew = try guest.loginShell("command -v brew")
        try #require(brew.status == 0, "brew on a login shell's PATH: \(brew)")
        print("Homebrew from its package: \(brew.output)")

        let image = "\(home)/Downloads/\(dmg.lastPathComponent)"
        try environment.run(environment.cli, "vm", "copy", dmg.path, "\(name):\(image)")
        try guest.root("chown \(guest.user):staff '\(image)'")
        try guest.loginShell("\(Self.brewEnvironment) brew tap-new --no-git osmates/local >/dev/null").expectWorked()
        let casks = try guest.loginShell("brew --repository osmates/local").output + "/Casks"
        let installed = try await guest.installsTheCask(
            rendered: Self.cask(of: dmg, downloads: "file://\(home)/Downloads/", in: environment),
            orSeeded: Self.cask(of: dmg, downloads: nil, in: environment), image: image, casks: casks)
        try #require(installed, "brew install --cask")

        #expect(
            try guest.root("codesign --verify --deep --strict \(Self.installed) 2>&1 && echo valid || true") == "valid")
        let assessment = try guest.root("spctl --assess --type execute -vv \(Self.installed) 2>&1 || true")
        #expect(assessment.contains("accepted"), "spctl: \(assessment)")
        #expect(try guest.target(of: "/opt/homebrew/bin/osmates") == Self.command)

        try await guest.screen.opensTerminal(user: guest.user)
        try await guest.screen.type("osmates --version\n", to: "Terminal")
        let version = try guest.version()
        var asked = false
        #expect(
            try await guest.screen.shows(timeout: .seconds(20)) { lines in
                asked = asked || lines.contains { $0.text.contains("downloaded from the Internet") }
                return lines.contains { $0.text.trimmingCharacters(in: .whitespaces) == version }
            }, "osmates --version before OSMates opened: \(guest.screen.textOrError())")
        print("Gatekeeper before the first open of the cask's app: \(asked ? "asked" : "did not ask").")
        if asked {
            withKnownIssue("Gatekeeper asks about osmates before OSMates' first open; the cask needs a caveat") {
                Issue.record("Gatekeeper asked before the first open: \(guest.screen.textOrError())")
            }
        }
        try guest.root("pkill -x Terminal; true")

        try guest.asUser("open -a \(Self.installed)")
        if try await guest.screen.shows(timeout: .seconds(30), { $0.contains { $0.text.contains("downloaded from") } })
        {
            try await guest.answersGatekeepersQuestion()
        }
        #expect(try await guest.showsTheWelcome(), "the cask's app: \(guest.screen.textOrError())")
        if try guest.isTranslocated() {
            let process = try guest.root("ps -axo command= | grep '[O]SMates' || true")
            withKnownIssue("macOS translocates the app Homebrew installed") {
                Issue.record("OSMates runs from AppTranslocation: \(process)")
            }
        }
        try await guest.registersFromTheWelcome()
        try await guest.closesTheWelcome()

        try await guest.opensCommandLineSettings(until: "/opt/homebrew/bin/osmates")
        let settings = try guest.screen.lines()
        // By letters alone: Vision can drop a dot, read the two hyphens as one dash or join the title and the link.
        let row = try #require(
            settings.first { Self.letters($0.text).hasPrefix("osmatesinTerminal") }, "\(guest.screen.textOrError())")
        let owner = try #require(
            settings.first { $0.text.contains("From Homebrew") }, "\(guest.screen.textOrError())")
        #expect(
            settings.contains { $0.text.contains("/opt/homebrew/bin/osmates") && abs($0.y - row.y) < row.height },
            "Homebrew's link beside its title: \(guest.screen.textOrError())")
        #expect(
            settings.contains { Self.letters($0.text).contains("brewuninstallcaskosmates") },
            "the uninstall command: \(guest.screen.textOrError())")
        // Below the row, the finder can take the Copy button for a switch.
        if let found = try guest.screen.switchCentre(inRowOf: row) {
            #expect(found.y > owner.y + owner.height, "a switch in Homebrew's row at \(found)")
        }
        try await guest.screen.key("cmd+w", to: "OSMates")
        let status = try guest.loginShell("osmates status")
        #expect(status.status == 0 && status.output.contains("osmatesd \(version), pid"), "osmates status: \(status)")

        try guest.asUser("\(Self.installed)/Contents/MacOS/OSMates --unregister-daemon >/dev/null 2>&1 || true")
        try guest.root("pkill -x OSMates; true")
        let library = "\(home)/Library/Application Support/OSMates"
        let kept = try guest.root("find '\(library)' | sort")
        try guest.loginShell("\(Self.brewEnvironment) brew uninstall --cask --zap osmates/local/osmates").expectWorked()

        #expect(try guest.root("[ -e \(Self.installed) ] && echo there || echo gone") == "gone")
        #expect(try guest.target(of: "/opt/homebrew/bin/osmates") == nil)
        #expect(try guest.root("find '\(library)' | sort") == kept, "the zap changed the library")
        // Homebrew keeps the disk image it downloaded in its own cache until a cleanup.
        try guest.loginShell("\(Self.brewEnvironment) brew cleanup --prune=all").expectWorked()
        let left = try guest.root("find \(home)/Library -iname '*osmates*' 2>/dev/null | sort").split(separator: "\n")
            .map(String.init).filter { !$0.hasPrefix(library) }
        #expect(left.isEmpty, "the zap left \(left)")
    }

    static func letters(_ text: String) -> String {
        String(text.unicodeScalars.filter(CharacterSet.alphanumerics.contains))
    }

    // A stopped clone of the macOS base, started, as the base's account (ADR-0112).
    static func clonesTheBase(as name: String, in environment: IntegrationEnvironment) async throws -> Guest {
        let settings = MacOSBase.Settings.current
        let ipsw = try #require(settings.ipsw, "OSMATES_MACOS_BASE needs OSMATES_MACOS_IPSW")
        let run = try await MacOSBase.run(ipsw, in: environment)
        let (base, _) = try MacOSBase.resolve(try #require(settings.base), for: run, in: environment)
        let (machine, took) = try MacOSBase.clone(base.name, as: name, in: environment)
        print("Cloned \(base.name) as \(name) in \(took).")
        try environment.run(environment.cli, "vm", "start", name)
        #expect(
            try await environment.eventually(timeout: .seconds(600)) {
                try environment.screenText(of: name).contains("Finder")
            }, "the desktop did not appear")
        #expect(
            try await environment.eventually(timeout: .seconds(60)) {
                (try? environment.guestOutput(name, "id", "-un")) == "root"
            }, "the guest agent")
        let screen = MacScreen(machine: name, height: try #require(machine.display).height, environment: environment)
        return try Guest(machine: name, screen: screen, environment: environment, user: machine.account.user)
    }

    // The cask on the host, by the release's own script; downloads nil keeps the disk image of its GitHub release.
    static func cask(of dmg: URL, downloads: String?, in environment: IntegrationEnvironment) throws -> URL {
        let folder = environment.workDirectory.appending(path: "cask-\(UUID().uuidString.prefix(8))")
        let script = IntegrationEnvironment.repository.appending(path: "scripts/release/cask.sh")
        let rendered = try IntegrationEnvironment.run(
            URL(filePath: "/usr/bin/env"),
            (downloads.map { ["OSMATES_CASK_DOWNLOADS=\($0)"] } ?? []) + [script.path, "write", dmg.path, folder.path])
        return URL(filePath: rendered.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

extension IntegrationTests.ReleaseInstall.Guest {
    struct ShellRun: CustomStringConvertible {
        var status: Int32
        var output: String

        var description: String { "exit \(status): \(output)" }

        func expectWorked(sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(status == 0, "\(self)", sourceLocation: sourceLocation)
        }
    }

    // A login zsh as Terminal starts it, which reads /etc/zprofile and ~/.zprofile.
    @discardableResult
    func loginShell(_ command: String) throws -> ShellRun {
        let quoted = command.replacing("'", with: "'\\''")
        let output = try asUser("cd \(home) && HOME=\(home) /bin/zsh -l -c '\(quoted)' 2>&1; echo \"exit=$?\"")
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let status = lines.last.flatMap { Int32($0.dropFirst("exit=".count)) } ?? -1
        return ShellRun(status: status, output: lines.dropLast().joined(separator: "\n"))
    }

    // Read with readlink, never followed; nil without a link.
    func target(of path: String) throws -> String? {
        let target = try root("readlink '\(path)' || true")
        return target.isEmpty ? nil : target
    }

    // As root on the throwaway clone; what was there is logged.
    func movesAside(_ paths: [String]) throws -> String {
        try paths.map { path in
            try root(
                "if [ -e '\(path)' ] || [ -L '\(path)' ]; then mv '\(path)' '\(path).before-test' && echo '\(path) moved';"
                    + " else echo 'no \(path)'; fi")
        }.joined(separator: ", ")
    }

    // Settings > Command Line, which shows the link and the PATH at its top.
    func opensCommandLineSettings(until text: String = "osmates in Terminal") async throws {
        try await screen.key("cmd+comma", to: "OSMates")
        #expect(
            try await screen.shows(timeout: .seconds(30)) { $0.contains { $0.text == "Command Line" } },
            "Settings: \(screen.textOrError())")
        try screen.clicks("Command Line")
        #expect(
            try await screen.shows(timeout: .seconds(30)) { lines in lines.contains { $0.text.contains(text) } },
            "the Command Line pane: \(screen.textOrError())")
    }

    // When Homebrew refuses the file:// URL, the release's cask with the disk image already in Homebrew's cache.
    func installsTheCask(rendered: URL, orSeeded release: URL, image: String, casks: String) async throws -> Bool {
        let staged = "\(home)/Downloads/osmates.rb"
        try environment.run(environment.cli, "vm", "copy", rendered.path, "\(machine):\(staged)")
        try root("chown \(user):staff '\(staged)'")
        let install = "\(IntegrationTests.ReleaseInstall.brewEnvironment) brew install --cask osmates/local/osmates"
        try asUser("mkdir -p '\(casks)' && cp '\(staged)' '\(casks)/osmates.rb'")
        let first = try loginShell(install)
        print("brew install --cask from file://: \(first)")
        if first.status == 0 { return true }

        try environment.run(environment.cli, "vm", "copy", release.path, "\(machine):\(staged)")
        try root("chown \(user):staff '\(staged)'")
        try asUser("cp '\(staged)' '\(casks)/osmates.rb'")
        let cache = try loginShell("brew --cache --cask osmates/local/osmates").output
        try asUser("mkdir -p \"$(dirname '\(cache)')\" && cp '\(image)' '\(cache)'")
        let seeded = try loginShell(install)
        print("brew install --cask from its cache: \(seeded)")
        return seeded.status == 0
    }
}
