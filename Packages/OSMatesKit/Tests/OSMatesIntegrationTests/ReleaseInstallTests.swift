import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// A release on a clean macOS machine from OSMATES_MACOS_IPSW (ADR-0083).
extension IntegrationTests {
    @Suite(
        .enabled(
            if: IntegrationEnvironment.setting("OSMATES_MACOS_IPSW") != nil
                && (IntegrationEnvironment.setting("OSMATES_RELEASE_APP") != nil
                    || IntegrationEnvironment.setting("OSMATES_RELEASE_DMG") != nil
                    || IntegrationEnvironment.setting("OSMATES_RELEASE_PREVIOUS_DMG") != nil),
            "Set OSMATES_MACOS_IPSW, and OSMATES_RELEASE_APP, OSMATES_RELEASE_DMG or OSMATES_RELEASE_PREVIOUS_DMG."))
    struct ReleaseInstall {
        static let app = IntegrationEnvironment.setting("OSMATES_RELEASE_APP").map { URL(filePath: $0) }
        static let dmg = IntegrationEnvironment.setting("OSMATES_RELEASE_DMG").map { URL(filePath: $0) }
        static let previousDMG = IntegrationEnvironment.setting("OSMATES_RELEASE_PREVIOUS_DMG").map {
            URL(filePath: $0)
        }
        static let user = "osmates"
        static let password = "osmates-test"
        // A standard account beside the provisioned administrator.
        static let otherUser = "other"
        static let otherName = "Other Account"
        static let otherPassword = "other-test"
        // German and Japanese before English, so that no launch in English comes before theirs.
        static let languages = [("de", "de_DE"), ("ja", "ja_JP"), ("en", "en_US")]
        static let installed = "/Applications/OSMates.app"
        static let downloaded = "/Users/\(user)/Downloads/OSMates.app"
        static let volume = "/Volumes/OSMates"
        static let moveMessage = "Move OSMates to the Applications folder"

        let environment = IntegrationEnvironment.current

        // One install from the IPSW, 10 to 20 minutes, serves every case.
        @Test(
            .enabled(
                if: IntegrationEnvironment.setting("OSMATES_RELEASE_APP") != nil
                    || IntegrationEnvironment.setting("OSMATES_RELEASE_DMG") != nil),
            .timeLimit(.minutes(150)))
        func installsOnACleanMac() async throws {
            let environment = try #require(environment)
            let name = "it-release-\(UUID().uuidString.prefix(8).lowercased())"
            defer { environment.remove(name) }
            let guest = try await Self.installsMacOS(name, in: environment)

            if let app = Self.app {
                try await opensInEachLanguage(app, in: guest)
                try refusesToRegisterFromADiskImage(in: guest)
            }
            if let dmg = Self.dmg {
                try await passesGatekeeper(dmg, in: guest)
                try await registersFromApplications(in: guest)
                try await launchesAWorker(in: guest)
                try await anotherAccountRegistersItsOwnService(in: guest)
            }
        }

        // osmatesd keeps running the earlier build until it restarts (ADR-0083).
        @Test(
            .enabled(
                if: IntegrationEnvironment.setting("OSMATES_RELEASE_PREVIOUS_DMG") != nil,
                "Set OSMATES_RELEASE_PREVIOUS_DMG to a release older than the feed's newest beta."),
            .timeLimit(.minutes(150)))
        func updatesThroughSparkle() async throws {
            let environment = try #require(environment)
            let previous = try #require(Self.previousDMG)
            let name = "it-update-\(UUID().uuidString.prefix(8).lowercased())"
            defer { environment.remove(name) }
            let guest = try await Self.installsMacOS(name, in: environment)

            try await guest.dragsToApplications(try guest.downloads(previous))
            try guest.asUser("diskutil eject \(Self.volume) >/dev/null")
            try guest.asUser("open -a \(Self.installed)")
            try await guest.answersGatekeepersQuestion()
            #expect(try await guest.showsTheLibrary(), "the earlier release: \(guest.screen.textOrError())")
            try await guest.registers()
            let earlier = try guest.version()
            let process = try guest.appProcess()

            try await guest.includesBetaVersions()
            try await guest.screen.choosesFromAppMenu("Check for Updates", of: "OSMates")
            var offered: String?
            #expect(
                try await guest.screen.shows(timeout: .seconds(120)) { lines in
                    offered = lines.map(\.text).joined(separator: " ")
                        .firstMatch(of: /OSMates (\d+\.\d+\.\d+) is now available/).map { String($0.output.1) }
                    return offered != nil
                }, "Sparkle's offer: \(guest.screen.textOrError())")
            let newer = try #require(offered)
            #expect(newer != earlier, "Sparkle offered the installed \(earlier)")
            let notes = IntegrationEnvironment.repository.appending(path: "docs/releases/\(newer).md")
            if let words = (try? String(contentsOf: notes, encoding: .utf8)).flatMap(Self.firstWords(ofNotes:)) {
                #expect(
                    try await guest.screen.shows(timeout: .seconds(30)) {
                        $0.map(\.text).joined(separator: " ").contains(words)
                    }, "the notes of \(newer), from '\(words)': \(guest.screen.textOrError())")
            } else {
                print("\(newer) has no notes in docs/releases.")
            }

            try guest.screen.clicks("Install Update")
            #expect(
                try await guest.screen.shows(timeout: .seconds(600)) {
                    $0.contains { $0.text == "Install and Relaunch" }
                },
                "Sparkle's download: \(guest.screen.textOrError())")
            try guest.screen.clicks("Install and Relaunch")
            var relaunched = ""
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    relaunched = try guest.appProcess()
                    return try guest.version() == newer && !relaunched.isEmpty && relaunched != process
                }, "the relaunch: \(guest.screen.textOrError())")
            let asked = try await guest.screen.shows(timeout: .seconds(20)) { lines in
                lines.contains { $0.text.contains("downloaded from the Internet") }
            }
            #expect(!asked, "Gatekeeper asked about the update: \(guest.screen.textOrError())")
            #expect(try guest.root("codesign --verify --deep --strict \(Self.installed) && echo valid") == "valid")
            let assessed = try guest.root("spctl --assess --type execute -vv \(Self.installed) 2>&1")
            #expect(
                assessed.contains("accepted") && assessed.contains("source=Notarized Developer ID"), "\(assessed)")
            #expect(try !guest.isTranslocated(), "the updated copy was translocated")
            try await Task.sleep(for: .seconds(10))
            #expect(try guest.appProcess() == relaunched, "the updated OSMates quit after it opened")
            let crashed = try guest.crashReports()
            #expect(crashed.isEmpty, "crash reports \(crashed.sorted())")
            let daemon = try guest.asUser("\(Self.installed)/Contents/Helpers/osmates status 2>&1 || true")
            let question =
                try guest.screen.lines().contains { $0.text.contains("Check for updates automatically?") }
                ? "; Sparkle asked about automatic checks" : ""
            print("Sparkle updated OSMates \(earlier) to \(newer); \(daemon)\(question).")
        }

        static func installsMacOS(_ name: String, in environment: IntegrationEnvironment) async throws -> Guest {
            let ipsw = try #require(IntegrationEnvironment.setting("OSMATES_MACOS_IPSW"))
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let machine = try decoder.decode(
                MachineConfiguration.self,
                from: Data(
                    IntegrationEnvironment.run(
                        environment.cli,
                        ["vm", "create", name, "--image", "macos"] + (ipsw == "latest" ? [] : ["--ipsw", ipsw])
                            + ["--user", user, "--password-stdin", "--json"],
                        input: password + "\n", timeout: .seconds(ipsw == "latest" ? 7200 : 2700)
                    ).utf8))
            try environment.run(environment.cli, "vm", "start", name)
            #expect(
                try await environment.eventually(timeout: .seconds(600)) {
                    try environment.screenText(of: name).contains("Finder")
                }, "the desktop did not appear")
            // The creation installed the agent (ADR-0080).
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    (try? environment.guestOutput(name, "id", "-un")) == "root"
                }, "the guest agent")
            let screen = MacScreen(
                machine: name, height: try #require(machine.display).height, environment: environment)
            return try Guest(machine: name, screen: screen, environment: environment)
        }

        // The first words of the first line of the notes that is not a heading, without Markdown's marks.
        static func firstWords(ofNotes notes: String) -> String? {
            notes.split(separator: "\n").lazy.map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty && !$0.hasPrefix("#") }
                .map { line in
                    line.drop { "-*+ ".contains($0) }.filter { !"*_`[]".contains($0) }.split(separator: " ")
                        .prefix(3).joined(separator: " ")
                }
        }

        // A new copy per language: macOS 27 was reported to crash a first launch in a language other than English.
        func opensInEachLanguage(_ app: URL, in guest: Guest) async throws {
            let archive = guest.environment.workDirectory.appending(path: "release-app.zip")
            defer { try? FileManager.default.removeItem(at: archive) }
            try IntegrationEnvironment.run(
                URL(filePath: "/usr/bin/ditto"), ["-c", "-k", "--keepParent", app.path, archive.path])
            try guest.environment.run(
                guest.environment.cli, "vm", "copy", archive.path, "\(guest.machine):/private/tmp/app.zip")
            for (language, locale) in Self.languages {
                let folder = "/Applications/\(language)"
                let copy = "\(folder)/OSMates.app"
                try guest.root("rm -rf \(folder) && ditto -x -k /private/tmp/app.zip \(folder)")
                try guest.root("chown -R \(Self.user):staff \(folder)")
                #expect(try guest.root("codesign --verify --deep --strict \(copy) && echo valid") == "valid")
                #expect(try !guest.hasQuarantine(copy), "a copy through the agent is not a download")
                try guest.forgetsTheApp()
                try guest.asUser("defaults write -g AppleLanguages -array \(language)")
                try guest.asUser("defaults write -g AppleLocale \(locale)")
                let reports = try guest.crashReports()
                try guest.asUser("open -a \(copy)")
                #expect(
                    try await guest.showsTheLibrary(),
                    "\(language): the library did not appear: \(guest.screen.textOrError())")
                let process = try guest.appProcess()
                try await Task.sleep(for: .seconds(10))
                #expect(try guest.appProcess() == process, "\(language): OSMates quit after it opened")
                let crashed = try guest.crashReports().subtracting(reports)
                #expect(crashed.isEmpty, "\(language): crash reports \(crashed.sorted())")
                print("OSMates opened for the first time with the system in \(language), process \(process).")
                try guest.forgetsTheApp()
                try guest.root("rm -rf \(folder)")
            }
            try guest.asUser("defaults delete -g AppleLanguages; defaults delete -g AppleLocale; true")
        }

        // A disk image is read-only, so its app would register osmatesd at a place that goes away.
        func refusesToRegisterFromADiskImage(in guest: Guest) throws {
            try guest.root(
                "rm -rf /private/tmp/release /private/tmp/release.dmg"
                    + " && ditto -x -k /private/tmp/app.zip /private/tmp/release"
                    + " && diskutil image create from --volumeName OSMates /private/tmp/release"
                    + " /private/tmp/release.dmg >/dev/null"
                    + " && diskutil image attach --readOnly --nobrowse /private/tmp/release.dmg >/dev/null")
            defer { _ = try? guest.root("diskutil eject \(Self.volume)") }
            let refusal = try guest.asUser(
                "\(Self.volume)/OSMates.app/Contents/MacOS/OSMates --register-daemon 2>&1; echo \"exit $?\"")
            #expect(refusal.contains("read-only volume") && refusal.hasSuffix("exit 1"), "\(refusal)")
        }

        func passesGatekeeper(_ dmg: URL, in guest: Guest) async throws {
            let download = try guest.downloads(dmg)
            let image = try guest.root(
                "spctl --assess --type open --context context:primary-signature -vv '\(download)' 2>&1")
            #expect(image.contains("accepted") && image.contains("source=Notarized Developer ID"), "\(image)")

            try guest.forgetsTheApp()
            try guest.root("rm -rf \(Self.installed) \(Self.downloaded)")
            try await guest.dragsToApplications(download)
            // A copy not made by Finder keeps the image's quarantine.
            try guest.root(
                "ditto \(Self.volume)/OSMates.app \(Self.downloaded) && chown -R \(Self.user):staff \(Self.downloaded)")
            for copy in [Self.installed, Self.downloaded, "\(Self.installed)/Contents/Helpers/OSMatesWorker.app"] {
                #expect(try guest.hasQuarantine(copy), "\(copy) is not quarantined")
            }
            try guest.asUser("diskutil eject \(Self.volume) >/dev/null")

            // Offline, Gatekeeper has the disk image's stapled ticket and no other (ADR-0083 point 4).
            try guest.network(on: false)
            defer { _ = try? guest.network(on: true) }
            let offline = try guest.root("spctl --assess --type execute -vv \(Self.installed) 2>&1")
            #expect(
                offline.contains("accepted") && offline.contains("source=Notarized Developer ID"),
                "offline, the copied app: \(offline)")
            try guest.asUser("open -a \(Self.installed)")
            try await guest.answersGatekeepersQuestion()
            #expect(try await guest.showsTheLibrary(), "the first launch offline: \(guest.screen.textOrError())")
            #expect(try !guest.isTranslocated(), "the copy Finder made in Applications was translocated")
            #expect(try guest.offersRegister(), "the copy in Applications: \(guest.screen.textOrError())")
            let crashed = try guest.crashReports()
            #expect(crashed.isEmpty, "crash reports \(crashed.sorted())")
            try guest.network(on: true)

            try guest.forgetsTheApp()
            try guest.asUser("open \(Self.downloaded)")
            try await guest.answersGatekeepersQuestion()
            #expect(
                try await guest.screen.shows(timeout: .seconds(60)) {
                    $0.contains { $0.text.contains(Self.moveMessage) }
                }, "a copy opened from Downloads: \(guest.screen.textOrError())")
            #expect(try guest.isTranslocated(), "the copy in Downloads was not translocated")

            // Recorded only: reports differ on whether later launches are translocated too.
            try guest.forgetsTheApp()
            try guest.asUser("open \(Self.downloaded)")
            var asked = false
            #expect(
                try await guest.screen.shows(timeout: .seconds(90)) { lines in
                    asked = lines.contains { $0.text.contains("downloaded from the Internet") }
                    return asked || lines.contains { $0.text.contains("OSMates Is Not Running") }
                }, "the second launch from Downloads: \(guest.screen.textOrError())")
            if asked {
                try await guest.answersGatekeepersQuestion()
                #expect(try await guest.showsTheLibrary(), "the second launch: \(guest.screen.textOrError())")
            }
            let again = try guest.isTranslocated() ? "translocated" : "in place"
            var offer = "shows neither the move message nor Register"
            if try guest.screen.lines().contains(where: { $0.text.contains(Self.moveMessage) }) {
                offer = "says to move it"
            } else if try guest.offersRegister() {
                offer = "offers Register"
            }
            print(
                "The copy in Downloads opened a second time\(asked ? ", after Gatekeeper asked again" : ""): \(again),"
                    + " \(offer).")
            try guest.forgetsTheApp()
        }

        // After the Gatekeeper cases, since a registered service would take the place of the move message.
        func registersFromApplications(in guest: Guest) async throws {
            try guest.asUser("open -a \(Self.installed)")
            #expect(try await guest.showsTheLibrary(), "the copy in Applications: \(guest.screen.textOrError())")
            #expect(try !guest.isTranslocated(), "the copy in Applications was translocated")
            try await guest.registers()
            print("After Register: \(guest.screen.textOrError())")
        }

        // A macOS guest runs no machines, so the worker reports Virtualization's failure; Gatekeeper must not ask.
        func launchesAWorker(in guest: Guest) async throws {
            let cli = "\(Self.installed)/Contents/Helpers/osmates"
            try guest.asUser("\(cli) vm create worker-check --memory 2G --disk 8G >/dev/null")
            try guest.asUser("\(cli) vm start worker-check >/dev/null")
            let asked = try await guest.screen.shows(timeout: .seconds(20)) { lines in
                lines.contains { $0.text.contains("downloaded from the Internet") }
            }
            #expect(!asked, "Gatekeeper asked about the worker: \(guest.screen.textOrError())")
            var status: VirtualMachineStatus?
            #expect(
                try await guest.environment.eventually(timeout: .seconds(120)) {
                    status = try guest.info(of: "worker-check", cli: cli).status
                    return status?.state == .failed || status?.state == .running
                }, "the worker did not report: \(String(describing: status))")
            print(
                "The worker of the quarantined copy: \(status?.state.rawValue ?? "nothing"), \(status?.detail ?? "")")
        }

        func anotherAccountRegistersItsOwnService(in guest: Guest) async throws {
            try guest.root(
                "sysadminctl -addUser \(Self.otherUser) -fullName '\(Self.otherName)' -password \(Self.otherPassword)"
                    + " 2>&1")
            // Terminal asks before it quits a shell that runs a command.
            try guest.root("pkill -x OSMates; pkill -x Terminal; true")
            try guest.asUser("open -a Finder")
            try await guest.screen.key("alt+shift+cmd+q", to: "Finder")
            try await guest.screen.signsIn(as: Self.otherName, password: Self.otherPassword)
            try await guest.screen.passesSetupAssistant()

            let other = try Guest(
                machine: guest.machine, screen: guest.screen, environment: guest.environment, user: Self.otherUser)
            try other.asUser("open -a \(Self.installed)")
            var asked = false
            #expect(
                try await other.screen.shows(timeout: .seconds(90)) { lines in
                    asked = lines.contains { $0.text.contains("downloaded from the Internet") }
                    return asked || lines.contains { $0.text.contains("OSMates Is Not Running") }
                }, "\(Self.otherUser)'s first launch: \(other.screen.textOrError())")
            if asked {
                try await other.answersGatekeepersQuestion()
                #expect(try await other.showsTheLibrary(), "\(Self.otherUser): \(other.screen.textOrError())")
            }
            #expect(try !other.isTranslocated(), "\(Self.otherUser)'s launch was translocated")
            let status = try await other.registers()
            let pid = try #require(status.firstMatch(of: /pid (\d+)/)?.output.1, "\(status)")
            #expect(
                try other.root("ps -o user= -p \(pid)") == Self.otherUser, "osmatesd \(pid) is not \(Self.otherUser)'s")
            let crashed = try other.crashReports()
            #expect(crashed.isEmpty, "crash reports \(crashed.sorted())")
            print(
                "Another account opened the copy in Applications\(asked ? " after Gatekeeper asked again" : ""):"
                    + " \(status).")
        }

        // The machine through its agent: as root, or in an account's session for what reaches its window server.
        struct Guest {
            let machine: String
            let screen: MacScreen
            let environment: IntegrationEnvironment
            let user: String
            let uid: String

            init(
                machine: String, screen: MacScreen, environment: IntegrationEnvironment,
                user: String = ReleaseInstall.user
            ) throws {
                self.machine = machine
                self.screen = screen
                self.environment = environment
                self.user = user
                uid = try environment.guestOutput(machine, "id", "-u", user)
            }

            var home: String { "/Users/\(user)" }

            @discardableResult
            func root(_ script: String) throws -> String {
                try environment.guestOutput(machine, "/bin/sh", "-c", script)
            }

            @discardableResult
            func asUser(_ script: String) throws -> String {
                try environment.guestOutput(
                    machine, "launchctl", "asuser", uid, "sudo", "-u", user, "/bin/sh", "-c", script)
            }

            // A first launch: no process, preferences, saved windows or caches of an earlier one.
            func forgetsTheApp() throws {
                try root("pkill -x OSMates; sleep 1; true")
                try asUser("defaults delete com.osmates.OSMates 2>/dev/null; true")
                try asUser("rm -rf \"$(getconf DARWIN_USER_CACHE_DIR)com.osmates.OSMates\"")
                try root(
                    "rm -rf '\(home)/Library/Saved Application State/com.osmates.OSMates.savedState'"
                        + " \(home)/Library/Caches/com.osmates.OSMates"
                        + " \(home)/Library/HTTPStorages/com.osmates.OSMates")
            }

            func appProcess() throws -> String {
                try root("pgrep -x OSMates | head -1")
            }

            // Read from the file, which a bundle Sparkle replaced has new, where `defaults` can answer from its cache.
            func version() throws -> String {
                try root(
                    "/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString'"
                        + " \(ReleaseInstall.installed)/Contents/Info.plist")
            }

            func crashReports() throws -> Set<String> {
                let listing = try root(
                    "ls \(home)/Library/Logs/DiagnosticReports /Library/Logs/DiagnosticReports"
                        + " 2>/dev/null | grep -i '^OSMates' || true")
                return Set(listing.split(separator: "\n").map(String.init))
            }

            // A disk image as Safari leaves it in Downloads.
            func downloads(_ image: URL) throws -> String {
                let download = "\(home)/Downloads/\(image.lastPathComponent)"
                try environment.run(environment.cli, "vm", "copy", image.path, "\(machine):\(download)")
                try root("chown \(user):staff '\(download)'")
                try quarantinesAsSafari(download)
                #expect(try hasQuarantine(download), "the download is not quarantined")
                return download
            }

            // What Safari sets on a file it downloads, through the documented NSURLQuarantinePropertiesKey.
            func quarantinesAsSafari(_ path: String) throws {
                let script = """
                    ObjC.import("Foundation");
                    const properties = $({
                        LSQuarantineAgentName: "Safari", LSQuarantineType: "LSQuarantineTypeWebDownload"
                    });
                    const url = $.NSURL.fileURLWithPath("\(path)");
                    if (!url.setResourceValueForKeyError(properties, $.NSURLQuarantinePropertiesKey, $())) {
                        throw new Error("could not quarantine \(path)");
                    }
                    """
                try asUser("osascript -l JavaScript -e '\(script)'")
            }

            func hasQuarantine(_ path: String) throws -> Bool {
                try root("xattr -p com.apple.quarantine '\(path)' >/dev/null 2>&1 && echo yes || echo no") == "yes"
            }

            func isTranslocated() throws -> Bool {
                try root("ps -axo command= | grep -c '[A]ppTranslocation.*OSMates.app' || true") != "0"
            }

            // Nothing is registered for the account, so the library asks to register its background service.
            func showsTheLibrary() async throws -> Bool {
                try await screen.shows(timeout: .seconds(90)) { lines in
                    lines.contains { $0.text.contains("OSMates Is Not Running") }
                }
            }

            // Register's description, which a copy on a read-only volume replaces with the move message.
            func offersRegister() throws -> Bool {
                let lines = try screen.lines()
                return lines.contains { $0.text.contains("Register OSMates") }
                    && !lines.contains { $0.text.contains(ReleaseInstall.moveMessage) }
            }

            @discardableResult
            func registers() async throws -> String {
                try screen.clicks("Register")
                let version = try version()
                var status = ""
                #expect(
                    try await environment.eventually(timeout: .seconds(60)) {
                        status = try asUser("\(ReleaseInstall.installed)/Contents/Helpers/osmates status 2>&1 || true")
                        return status.hasPrefix("osmatesd \(version), pid ")
                    }, "\(user)'s osmates status: \(status)")
                return status
            }

            // Gatekeeper asks once before a downloaded app's first launch; its Open button is below the question.
            func answersGatekeepersQuestion() async throws {
                var question: ScreenText?
                #expect(
                    try await screen.shows(timeout: .seconds(60)) { lines in
                        question = lines.first { $0.text.contains("downloaded from the Internet") }
                        return question != nil
                    }, "Gatekeeper's question: \(screen.textOrError())")
                let asked = try #require(question)
                let open = try #require(
                    try screen.lines().filter { $0.text == "Open" && $0.y > asked.y }.min { $0.y < $1.y },
                    "Open in \(screen.textOrError())")
                try screen.vm("click", "\(open.x + open.width / 2)", "\(open.y + open.height / 2)")
            }

            // A switch in a grouped form shows no text, so the clicks walk left from the form's edge until it is on.
            func includesBetaVersions() async throws {
                try await screen.key("cmd+comma", to: "OSMates")
                #expect(
                    try await screen.shows(timeout: .seconds(30)) { $0.contains { $0.text == "Updates" } },
                    "Settings: \(screen.textOrError())")
                try screen.clicks("Updates")
                var form: [ScreenText] = []
                #expect(
                    try await screen.shows(timeout: .seconds(30)) { lines in
                        form = lines
                        return lines.contains { $0.text == "Include beta versions" }
                            && lines.contains { $0.text == "Check Now" }
                    }, "the Updates pane: \(screen.textOrError())")
                let label = try #require(form.first { $0.text == "Include beta versions" })
                let first = try #require(form.first { $0.text == "Check for updates automatically" })
                let last = try #require(form.first { $0.text == "Check Now" })
                let end = try #require(form.filter { $0.y >= first.y && $0.y <= last.y }.map { $0.x + $0.width }.max())
                let y = label.y + label.height
                for step in 1...10 {
                    try screen.vm("click", "\(end - step * label.height / 2)", "\(y)")
                    let on = try await environment.eventually(timeout: .seconds(2)) {
                        try asUser("defaults read com.osmates.OSMates includesBetaVersions 2>/dev/null || true") == "1"
                    }
                    if on {
                        try await screen.key("cmd+w", to: "OSMates")
                        return
                    }
                }
                Issue.record("Include beta versions stayed off: \(screen.textOrError())")
            }

            func dragsToApplications(_ image: String) async throws {
                try asUser("open '\(image)'")
                #expect(
                    try await environment.eventually(timeout: .seconds(120)) {
                        try root("test -d \(ReleaseInstall.volume)/OSMates.app && echo mounted || true") == "mounted"
                    }, "the disk image did not mount: \(screen.textOrError())")
                try asUser("open \(ReleaseInstall.volume)")
                try await screen.key("cmd+2", to: "Finder")
                var rows: (app: ScreenText, applications: ScreenText)?
                #expect(
                    try await screen.shows(timeout: .seconds(30)) { lines in
                        rows = Self.rows(in: lines)
                        return rows != nil
                    }, "the disk image's window: \(screen.textOrError())")
                let (app, applications) = try #require(rows)
                let fromX = app.x + app.width / 2
                let fromY = app.y + app.height / 2
                let toX = applications.x + applications.width / 2
                let toY = applications.y + applications.height / 2
                // The end twice: the pointer rests on the link before the drop.
                try screen.vm(
                    "drag", "\(fromX)", "\(fromY)", "\(fromX + 10)", "\(fromY + 10)", "\(toX)", "\(toY)", "\(toX)",
                    "\(toY)")
                #expect(
                    try await environment.eventually(timeout: .seconds(180)) {
                        try root(
                            "codesign --verify --deep --strict \(ReleaseInstall.installed) 2>/dev/null && echo valid"
                                + " || true") == "valid"
                    }, "Finder's copy in Applications: \(screen.textOrError())")
            }

            // The image's rows sit right of the sidebar, which has its own Applications and OSMates.
            static func rows(in lines: [ScreenText]) -> (app: ScreenText, applications: ScreenText)? {
                lines.filter { $0.text == "OSMates" }.flatMap { app in
                    lines.filter {
                        $0.text == "Applications" && abs($0.x - app.x) <= app.height
                            && abs($0.y - app.y) <= 3 * app.height
                    }.map { (app: app, applications: $0) }
                }.max { $0.app.x < $1.app.x }
            }

            func info(of name: String, cli: String) throws -> MachineInfo {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                return try decoder.decode(MachineInfo.self, from: Data(asUser("\(cli) vm info \(name) --json").utf8))
            }

            func network(on: Bool) throws {
                try root(
                    "networksetup -listallnetworkservices | tail -n +2 | tr -d '*' | while read -r service; do"
                        + " networksetup -setnetworkserviceenabled \"$service\" \(on ? "on" : "off"); done")
            }
        }
    }
}
