import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// A release on a clean macOS machine from OSMATES_MACOS_IPSW (ADR-0083), and its updates (ADR-0093).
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
        // What `--register-daemon` says from a disk image, and the title of the alert a copy there shows (ADR-0236).
        static let moveMessage = "Move OSMates to the Applications folder"
        static let moveAlert = "Move OSMates to Applications"
        // Page 1 of the Welcome window, whose title the window doesn't draw (ADR-0236).
        static let welcome = "Welcome to OSMates"
        static let servicePage = "Run Machines in the Background"
        static let welcomePages = [
            "Choose Your Desktop", "Set Up a Machine for Your Agents", "run virtual machines",
            "Sign In for OSMates Pro",
            "Help Improve OSMates", "Connect Your AI Agents", "OSMates Is Ready",
        ]
        // The library's and the welcome's title for a service that is off (ADR-0232).
        static let off = "Background Service Is Off"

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
                try await sendsNothingUntilTurnedOn(in: guest)
                try await launchesAWorker(in: guest)
                try await startsAMachineAtARealLogin(in: guest)
                try await anotherAccountRegistersItsOwnService(in: guest)
            }
        }

        // The relaunched app of a release built after ADR-0093 finishes the update unseen, and osmatesd runs the new
        // build from the same path.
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
            try await guest.installsAndRegisters(previous)
            let daemon = try guest.service()

            let (earlier, newer) = try await updatesThroughSparkle(guest)

            #expect(try guest.root("codesign --verify --deep --strict \(Self.installed) && echo valid") == "valid")
            let assessed = try guest.root("spctl --assess --type execute -vv \(Self.installed) 2>&1")
            #expect(
                assessed.contains("accepted") && assessed.contains("source=Notarized Developer ID"), "\(assessed)")
            #expect(try !guest.isTranslocated(), "the updated copy was translocated")
            let relaunched = try guest.appProcess()
            let background = try await guest.finishesUnseen(from: daemon, to: newer)
            #expect(try guest.appProcess() == relaunched, "the updated OSMates quit after it opened")
            let crashed = try guest.crashReports()
            #expect(crashed.isEmpty, "crash reports \(crashed.sorted())")
            let question =
                try guest.screen.lines().contains { $0.text.contains("Check for updates automatically?") }
                ? "; Sparkle asked about automatic checks" : ""
            print(
                "Sparkle updated OSMates \(earlier) to \(newer); Background Items Added "
                    + "\(background ? "showed" : "did not show")\(question).")
        }

        // A creation that downloads does not hold an update: the relaunched app finishes without asking, and the new
        // osmatesd goes on with the download (ADR-0093 point 6). Downloads in the guest go at 1 MB/s.
        @Test(
            .enabled(
                if: IntegrationEnvironment.setting("OSMATES_RELEASE_PREVIOUS_DMG") != nil,
                "Set OSMATES_RELEASE_PREVIOUS_DMG to a release older than the feed's newest beta."),
            .timeLimit(.minutes(150)))
        func anUpdateGoesOnWithADownload() async throws {
            let environment = try #require(environment)
            let previous = try #require(Self.previousDMG)
            let name = "it-update-dl-\(UUID().uuidString.prefix(8).lowercased())"
            defer { environment.remove(name) }
            let guest = try await Self.installsMacOS(name, in: environment)
            try await guest.installsAndRegisters(previous)
            let daemon = try guest.service()
            let cli = "\(Self.installed)/Contents/Helpers/osmates"
            let creation = "download-check"
            try guest.limitsDownloads(on: true)
            try guest.asUser("nohup \(cli) vm create \(creation) --memory 2G --disk 8G >/private/tmp/create.log 2>&1 &")
            var listed = ""
            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    listed = try guest.asUser("\(cli) vm list 2>&1 || true")
                    return listed.contains("creating     \(creation)")
                }, "the creation before the update: \(listed)")

            let (_, newer) = try await updatesThroughSparkle(guest)

            _ = try await guest.finishesUnseen(from: daemon, to: newer)
            listed = try guest.asUser("\(cli) vm list 2>&1 || true")
            #expect(listed.contains("creating     \(creation)"), "the creation after the update: \(listed)")
            try guest.limitsDownloads(on: false)
            var events = ""
            #expect(
                try await environment.eventually(timeout: .seconds(1800), every: .seconds(10)) {
                    events = try guest.asUser("\(cli) vm events \(creation) 2>&1 || true")
                    return events.contains("created")
                }, "the creation the new osmatesd went on with: \(events)")
        }

        // Finder may refuse to replace an app that runs; what it does is recorded, and either way the copy of the newer
        // release finishes the update (ADR-0083 point 10, ADR-0093 point 8).
        @Test(
            .enabled(
                if: IntegrationEnvironment.setting("OSMATES_RELEASE_PREVIOUS_DMG") != nil
                    && IntegrationEnvironment.setting("OSMATES_RELEASE_DMG") != nil,
                "Set OSMATES_RELEASE_PREVIOUS_DMG and OSMATES_RELEASE_DMG, an earlier and a later release."),
            .timeLimit(.minutes(150)))
        func updatesByDraggingOverTheOldCopy() async throws {
            let environment = try #require(environment)
            let (previous, dmg) = (try #require(Self.previousDMG), try #require(Self.dmg))
            let name = "it-update-drag-\(UUID().uuidString.prefix(8).lowercased())"
            defer { environment.remove(name) }
            let guest = try await Self.installsMacOS(name, in: environment)
            try await guest.installsAndRegisters(previous)
            let earlier = try guest.version()
            let daemon = try guest.service()
            let image = try guest.downloads(dmg)

            var finder = try await guest.dragsOverTheInstalledCopy(image)
            let replaced = try guest.version() != earlier
            if replaced {
                try guest.asUser("open -a \(Self.installed)")
                var asked = false
                let offered = try await guest.screen.shows(timeout: .seconds(60)) { lines in
                    asked = lines.contains { $0.text.contains("downloaded from the Internet") }
                    return asked || lines.contains { $0.text == "Relaunch" }
                }
                #expect(offered && !asked, "the replaced copy did not offer Relaunch: \(guest.screen.textOrError())")
                if asked {
                    finder += " Opening OSMates started the new copy, and Gatekeeper asked."
                    try await guest.answersGatekeepersQuestion()
                } else if offered {
                    try guest.screen.clicks("Relaunch")
                }
            } else {
                try guest.root("pkill -x OSMates; sleep 1; true")
                finder += " Then, with OSMates quit: " + (try await guest.dragsOverTheInstalledCopy(image))
                #expect(try guest.version() != earlier, "Finder did not replace OSMates once it quit")
                try guest.asUser("open -a \(Self.installed)")
                try await guest.answersGatekeepersQuestion()
            }
            try guest.asUser("diskutil eject \(Self.volume) >/dev/null")
            _ = try await guest.finishesUnseen(from: daemon, to: try guest.version())
            print("Dragging \(try guest.version()) over the running \(earlier) in Finder: \(finder)")
        }

        // An app elsewhere of another build than the one that runs the service says which copy runs it, and leaves its
        // osmatesd alone (ADR-0093 point 8).
        @Test(
            .enabled(
                if: IntegrationEnvironment.setting("OSMATES_RELEASE_PREVIOUS_DMG") != nil
                    && IntegrationEnvironment.setting("OSMATES_RELEASE_DMG") != nil,
                "Set OSMATES_RELEASE_PREVIOUS_DMG and OSMATES_RELEASE_DMG, an earlier and a later release."),
            .timeLimit(.minutes(150)))
        func copiesElsewhereLeaveTheDaemonAlone() async throws {
            let environment = try #require(environment)
            let (previous, dmg) = (try #require(Self.previousDMG), try #require(Self.dmg))
            let name = "it-update-copy-\(UUID().uuidString.prefix(8).lowercased())"
            defer { environment.remove(name) }
            let guest = try await Self.installsMacOS(name, in: environment)
            try await guest.installsAndRegisters(dmg)
            let daemon = try guest.service()
            let elsewhere = "\(guest.home)/Desktop/Elsewhere/OSMates.app"
            let image = try guest.downloads(previous)
            try guest.asUser(
                "hdiutil attach -nobrowse -readonly '\(image)' >/dev/null && mkdir -p \(guest.home)/Desktop/Elsewhere"
                    + " && ditto \(Self.volume)/OSMates.app \(elsewhere) && hdiutil detach \(Self.volume) >/dev/null")
            try guest.root("pkill -x OSMates; sleep 1; true")

            try guest.asUser("open \(elsewhere)")
            var asked = false
            var said = false
            #expect(
                try await guest.screen.shows(timeout: .seconds(90)) { lines in
                    asked = asked || lines.contains { $0.text.contains("downloaded from the Internet") }
                    said = lines.contains { $0.text.contains("runs the service") }
                    return asked || said
                }, "the copy elsewhere: \(guest.screen.textOrError())")
            if asked, !said {
                try await guest.answersGatekeepersQuestion()
                said = try await guest.screen.shows(timeout: .seconds(90)) {
                    $0.contains { $0.text.contains("runs the service") }
                }
            }
            #expect(
                said, "the copy elsewhere did not name the copy that runs the service: \(guest.screen.textOrError())")
            try await Task.sleep(for: .seconds(30))
            let service = try guest.service()
            #expect(
                service.processIdentifier == daemon.processIdentifier
                    && service.build.signature == daemon.build.signature,
                "osmatesd after the copy elsewhere opened: \(service)")
        }

        // From the earlier release's library through Sparkle's offer of the feed's newest beta and its notes, to the
        // relaunch: the versions before and after. OSMates 0.1.0 reads osmates.com's old feed address, which answers a
        // 301 to the public appcast (ADR-0216).
        func updatesThroughSparkle(_ guest: Guest) async throws -> (earlier: String, newer: String) {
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
            let words = try #require(
                (try? String(contentsOf: notes, encoding: .utf8)).flatMap(Self.firstWords(ofNotes:)),
                "docs/releases/\(newer).md, the notes of the offered release, is missing or has no text")
            #expect(
                try await guest.screen.shows(timeout: .seconds(30)) {
                    $0.map(\.text).joined(separator: " ").contains(words)
                }, "the notes of \(newer), from '\(words)': \(guest.screen.textOrError())")

            try guest.screen.clicks("Install Update")
            #expect(
                try await guest.screen.shows(timeout: .seconds(600)) {
                    $0.contains { $0.text == "Install and Relaunch" }
                },
                "Sparkle's download: \(guest.screen.textOrError())")
            try guest.screen.clicks("Install and Relaunch")
            var relaunched = ""
            #expect(
                try await guest.environment.eventually(timeout: .seconds(300)) {
                    relaunched = try guest.appProcess()
                    return try guest.version() == newer && !relaunched.isEmpty && relaunched != process
                }, "the relaunch: \(guest.screen.textOrError())")
            let asked = try await guest.screen.shows(timeout: .seconds(20)) { lines in
                lines.contains { $0.text.contains("downloaded from the Internet") }
            }
            #expect(!asked, "Gatekeeper asked about the update: \(guest.screen.textOrError())")
            return (earlier, newer)
        }

        static func installsMacOS(_ name: String, in environment: IntegrationEnvironment) async throws -> Guest {
            let ipsw = try #require(IntegrationEnvironment.setting("OSMATES_MACOS_IPSW"))
            let decoder = PublishedJSON.decoder()
            let machine = try decoder.decode(
                MachineDetails.self,
                from: Data(
                    IntegrationEnvironment.run(
                        environment.cli,
                        ["vm", "create", name, "--image", "macos"] + (ipsw == "latest" ? [] : ["--ipsw", ipsw])
                            // It reads English text and types at the login window, whatever this Mac's locale (ADR-0125).
                            + [
                                "--user", user, "--password-stdin", "--json", "--language", "en-US", "--keyboard",
                                "ABC",
                            ],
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
                    try await guest.showsTheWelcome(),
                    "\(language): the welcome did not appear: \(guest.screen.textOrError())")
                let process = try guest.appProcess()
                try await Task.sleep(for: .seconds(10))
                #expect(try guest.appProcess() == process, "\(language): OSMates quit after it opened")
                let crashed = try guest.crashReports().subtracting(reports)
                #expect(crashed.isEmpty, "\(language): crash reports \(crashed.sorted())")
                print("OSMates opened for the first time with the system in \(language), process \(process).")
                // The first run registered osmatesd from this copy, which goes (ADR-0106).
                try guest.forgetsTheApp()
                try guest.asUser("\(copy)/Contents/MacOS/OSMates --unregister-daemon 2>&1 || true")
                try guest.root("rm -rf \(folder)")
            }
            try guest.asUser("defaults delete -g AppleLanguages; defaults delete -g AppleLocale; true")
        }

        // A disk image is read-only, so its app would register osmatesd at a place that goes away; it says what the app
        // says (ADR-0106).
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
            #expect(refusal.contains(Self.moveMessage) && refusal.hasSuffix("exit 1"), "\(refusal)")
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
            #expect(try await guest.showsTheWelcome(), "the first launch offline: \(guest.screen.textOrError())")
            #expect(try !guest.isTranslocated(), "the copy Finder made in Applications was translocated")
            try await guest.registersFromTheWelcome()
            let crashed = try guest.crashReports()
            #expect(crashed.isEmpty, "crash reports \(crashed.sorted())")
            try guest.network(on: true)

            // The Downloads copy meets no service, as on a Mac where Applications never ran.
            try guest.forgetsTheApp()
            try guest.asUser("\(Self.installed)/Contents/MacOS/OSMates --unregister-daemon 2>&1 || true")
            try guest.asUser("open \(Self.downloaded)")
            try await guest.answersGatekeepersQuestion()
            #expect(
                try await guest.screen.shows(timeout: .seconds(60)) {
                    $0.contains { $0.text.contains(Self.moveAlert) }
                }, "a copy opened from Downloads: \(guest.screen.textOrError())")
            #expect(try guest.isTranslocated(), "the copy in Downloads was not translocated")
            // launchd can keep the unregistered job for a few seconds; one this copy registered stays.
            #expect(
                try await guest.environment.eventually(timeout: .seconds(30)) { try !guest.hasTheJob() },
                "the copy in Downloads registered osmatesd")
            #expect(try guest.recordedBuild() == nil, "the copy in Downloads recorded a registration")

            // Recorded only: reports differ on whether later launches are translocated too. A translocated one asks
            // to be moved and opens no window (ADR-0213).
            try guest.forgetsTheApp()
            try guest.asUser("open \(Self.downloaded)")
            var asked = false
            #expect(
                try await guest.screen.shows(timeout: .seconds(90)) { lines in
                    asked = lines.contains { $0.text.contains("downloaded from the Internet") }
                    return asked || lines.contains { $0.text.contains("OSMates Is Not Running") }
                        || lines.contains { $0.text.contains(Self.off) }
                        || lines.contains { $0.text.contains(Self.welcome) }
                        || lines.contains { $0.text.contains(Self.moveAlert) }
                }, "the second launch from Downloads: \(guest.screen.textOrError())")
            if asked {
                try await guest.answersGatekeepersQuestion()
                #expect(
                    try await guest.showsTheLibrary(orTheMoveMessage: true),
                    "the second launch: \(guest.screen.textOrError())")
            }
            let again = try guest.isTranslocated() ? "translocated" : "in place"
            var offer = "shows neither the move message nor Register"
            if try guest.screen.lines().contains(where: { $0.text.contains(Self.moveAlert) }) {
                offer = "says to move it"
            } else if try guest.offersRegister() {
                offer = "offers Register"
            }
            print(
                "The copy in Downloads opened a second time\(asked ? ", after Gatekeeper asked again" : ""): \(again),"
                    + " \(offer).")
            try guest.forgetsTheApp()
        }

        // After the Gatekeeper cases, since a registered service would take the place of the move message. The second
        // launch has neither the welcome nor Sparkle's question (ADR-0106).
        func registersFromApplications(in guest: Guest) async throws {
            try guest.asUser("open -a \(Self.installed)")
            #expect(try await guest.showsTheWelcome(), "the copy in Applications: \(guest.screen.textOrError())")
            #expect(try !guest.isTranslocated(), "the copy in Applications was translocated")
            let status = try await guest.registersFromTheWelcome()
            #expect(
                try await guest.screen.shows(timeout: .seconds(60)) { lines in
                    lines.contains { $0.text.contains("run virtual machines") }
                }, "the welcome in a macOS guest: \(guest.screen.textOrError())")
            print("The first machine in a macOS guest: \(guest.firstMachineWords())")
            #expect(
                try await guest.walksTheWelcome(to: "Send usage statistics")
                    && guest.screen.lines().contains { $0.text.contains("Send crash reports") },
                "the welcome's report switches: \(guest.screen.textOrError())")
            try await guest.closesTheWelcome()
            print("Registered from the welcome: \(status)")

            try guest.root("pkill -x OSMates; sleep 1; true")
            try guest.asUser("open -a \(Self.installed)")
            #expect(
                try await guest.screen.shows(timeout: .seconds(60)) { lines in
                    lines.contains { $0.text == "New Machine" || $0.text.contains("No Machines") }
                }, "the second launch: \(guest.screen.textOrError())")
            let asked = try await guest.screen.shows(timeout: .seconds(20)) { lines in
                lines.contains { $0.text.contains(Self.welcome) || $0.text.contains("Don’t Check") }
                    || lines.contains { $0.text.contains("Don't Check") }
            }
            #expect(!asked, "the second launch showed the welcome or Sparkle's question: \(guest.screen.textOrError())")
        }

        // ADR-0126: the first launch and the welcome leave the switches off, write none of their keys and make no Reports
        // folder; the release has OSMatesReportsURL. With OSMATES_RELEASE_FORCES_HANG, set only on a guest macOS whose
        // MetricKit reports a stopped app's hang, a stopped app's hang reaches its outbox while osmates.com resolves to
        // loopback alone in the guest, for IPv4 and IPv6; the step then turns the switch off and quits the app.
        func sendsNothingUntilTurnedOn(in guest: Guest) async throws {
            let reports = "\(guest.home)/Library/Application Support/OSMates/Reports"
            #expect(try guest.asUser("test -e '\(reports)' && echo present || echo absent") == "absent")
            for key in ["SendsCrashReports", "CrashReportsSince", "SendsUsageStatistics", "UsageStatisticsSince"] {
                #expect(
                    try guest.asUser("defaults read com.osmates.OSMates \(key) 2>/dev/null || echo absent") == "absent",
                    "\(key)")
            }
            #expect(
                try guest.root(
                    "/usr/libexec/PlistBuddy -c 'Print :OSMatesReportsURL' \(Self.installed)/Contents/Info.plist")
                    == "https://osmates.com/api/reports/v1")
            guard IntegrationEnvironment.setting("OSMATES_RELEASE_FORCES_HANG") != nil else {
                print("No OSMATES_RELEASE_FORCES_HANG: a stopped app's hang report is not checked.")
                return
            }
            try guest.root(
                "printf '127.0.0.1 osmates.com\\n::1 osmates.com\\n' >> /etc/hosts && dscacheutil -flushcache"
                    + "; killall -HUP mDNSResponder; true")
            let addresses = Set(
                try guest.root("dscacheutil -q host -a name osmates.com | awk '/address:/ {print $2}'")
                    .split(whereSeparator: \.isNewline).map(String.init))
            guard !addresses.isEmpty, addresses.isSubset(of: ["127.0.0.1", "::1"]) else {
                Issue.record("osmates.com resolves to \(addresses.sorted()) in the guest, not to loopback alone")
                return
            }
            defer {
                _ = try? guest.root("pkill -x OSMates; true")
                _ = try? guest.asUser(
                    "defaults delete com.osmates.OSMates SendsCrashReports; defaults delete com.osmates.OSMates"
                        + " CrashReportsSince; true")
            }
            try guest.asUser(
                "defaults write com.osmates.OSMates SendsCrashReports -bool YES && defaults write com.osmates.OSMates"
                    + " CrashReportsSince -date \"$(date -u '+%Y-%m-%d %H:%M:%S +0000')\"")
            for attempt in 1...2 {
                try guest.root("pkill -x OSMates; sleep 1; true")
                try guest.asUser("open -a \(Self.installed)")
                try await Task.sleep(for: .seconds(10))
                let app = try guest.appProcess()
                try guest.root("kill -STOP \(app); sleep 6; kill -CONT \(app)")
                let reached = try await guest.environment.eventually(timeout: .seconds(300), every: .seconds(10)) {
                    try guest.asUser(
                        "ls '\(reports)/outbox' '\(reports)/sent' 2>/dev/null | grep -c '^hang-' || true") != "0"
                }
                if reached {
                    print("A stopped app's hang reached the outbox at launch \(attempt)")
                    return
                }
            }
            Issue.record("no hang reached the outbox in 10 minutes and two launches")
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

        // ADR-0123: a real logout and login at the guest's login window. launchd runs the login job in the new session,
        // which asks osmatesd to start worker-check; the guest runs no machines, so the start and its retry fail and
        // osmatesd tells the person.
        func startsAMachineAtARealLogin(in guest: Guest) async throws {
            let cli = "\(Self.installed)/Contents/Helpers/osmates"
            try guest.asUser("\(cli) vm set worker-check --start-at-login >/dev/null")
            try guest.root("pkill -x OSMates; pkill -x Terminal; true")
            try guest.asUser("open -a Finder")
            try await guest.screen.key("alt+shift+cmd+q", to: "Finder")
            try await guest.screen.signsIn(as: Self.user, password: Self.password)

            let job = try await guest.loginJobRanOnce()
            #expect(try guest.runsOsmatesd(), "the login job started osmatesd")
            var events = ""
            #expect(
                try await guest.environment.eventually(timeout: .seconds(150), every: .seconds(5)) {
                    events = try guest.asUser("\(cli) vm events worker-check 2>&1 || true")
                    // Events live in osmatesd's memory, so the new osmatesd's list holds only this login's start.
                    return events.contains("starting") && events.contains("not started at login")
                }, "worker-check's events after the login: \(events)")
            print("The login job at a real login: \(job).")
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
                    return asked || lines.contains { $0.text.contains(Self.welcome) }
                }, "\(Self.otherUser)'s first launch: \(other.screen.textOrError())")
            if asked {
                try await other.answersGatekeepersQuestion()
                #expect(try await other.showsTheWelcome(), "\(Self.otherUser): \(other.screen.textOrError())")
            }
            #expect(try !other.isTranslocated(), "\(Self.otherUser)'s launch was translocated")
            let status = try await other.registersFromTheWelcome()
            let pid = try #require(status.firstMatch(of: /pid (\d+)/)?.output.1, "\(status)")
            #expect(
                try other.root("ps -o user= -p \(pid)") == Self.otherUser, "osmatesd \(pid) is not \(Self.otherUser)'s")
            let crashed = try other.crashReports()
            #expect(crashed.isEmpty, "crash reports \(crashed.sorted())")
            print(
                "Another account opened the copy in Applications\(asked ? " after Gatekeeper asked again" : ""):"
                    + " \(status).")

            // Its next login runs the login job, which starts no osmatesd: no machine of the account starts at login.
            try other.root("pkill -x OSMates; true")
            try other.asUser("open -a Finder")
            try await other.screen.key("alt+shift+cmd+q", to: "Finder")
            try await other.screen.signsIn(as: Self.otherName, password: Self.otherPassword)
            _ = try await other.loginJobRanOnce()
            try await Task.sleep(for: .seconds(20))
            #expect(try !other.runsOsmatesd(), "\(Self.otherUser)'s login started osmatesd")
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

            // osmatesd's job in the account's launchd domain, which only a registration makes.
            func hasTheJob() throws -> Bool {
                try asUser(
                    "launchctl print gui/\(uid)/com.osmates.OSMates.Daemon >/dev/null 2>&1 && echo yes || echo no")
                    == "yes"
            }

            // In the session's launchd domain, which a login makes new (ADR-0123).
            func loginJobRanOnce() async throws -> String {
                var job = ""
                #expect(
                    try await environment.eventually(timeout: .seconds(120), every: .seconds(2)) {
                        job = try asUser("launchctl print gui/\(uid)/com.osmates.OSMates.Login 2>&1 || true")
                        return job.contains("runs = 1") && job.contains("last exit code = 0")
                    }, "\(user)'s login job at the login: \(job)")
                return job.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { $0.hasPrefix("runs = ") || $0.hasPrefix("last exit code = ") }.joined(separator: ", ")
            }

            // Without a request, which would start it.
            func runsOsmatesd() throws -> Bool {
                try asUser(
                    "launchctl print gui/\(uid)/com.osmates.OSMates.Daemon 2>/dev/null | grep -cE '^[[:space:]]+pid = ' "
                        + "|| true") != "0"
            }

            func recordedBuild() throws -> String? {
                let build = try asUser("defaults read com.osmates.OSMates RegisteredDaemonBuild 2>/dev/null || true")
                return build.isEmpty ? nil : build
            }

            func isTranslocated() throws -> Bool {
                try root("ps -axo command= | grep -c '[A]ppTranslocation.*OSMates.app' || true") != "0"
            }

            // The welcome of a first launch, or the library of a release before it, which asks to register its
            // background service (ADR-0106).
            // Or, with `orTheMoveMessage`, the alert of a copy that has to move first (ADR-0213).
            func showsTheLibrary(orTheMoveMessage: Bool = false) async throws -> Bool {
                try await screen.shows(timeout: .seconds(90)) { lines in
                    lines.contains { $0.text.contains(ReleaseInstall.welcome) }
                        || lines.contains { $0.text.contains("OSMates Is Not Running") }
                        || lines.contains { $0.text.contains(ReleaseInstall.off) }
                        || (orTheMoveMessage && lines.contains { $0.text.contains(ReleaseInstall.moveMessage) })
                }
            }

            func showsTheWelcome() async throws -> Bool {
                try await screen.shows(timeout: .seconds(90)) { lines in
                    lines.contains { $0.text.contains(ReleaseInstall.welcome) }
                }
            }

            // The Welcome window's close, which finishes it later and opens the library (ADR-0236 point 14); a release
            // before it had a sheet with Not Now, or Done once the library had a machine.
            func closesTheWelcome() async throws {
                let lines = try screen.lines()
                let pages = [ReleaseInstall.welcome, ReleaseInstall.servicePage] + ReleaseInstall.welcomePages
                guard lines.contains(where: { line in pages.contains { line.text.contains($0) } }) else { return }
                if lines.contains(where: { $0.text == "Not Now" }) {
                    try screen.clicks("Not Now")
                } else if lines.contains(where: { $0.text == "Create Debian Machine" }) {
                    try screen.clicks("Done")
                } else {
                    try await screen.key("cmd+w", to: "OSMates")
                }
                #expect(
                    try await environment.eventually(timeout: .seconds(10)) {
                        let lines = try screen.lines()
                        return !lines.contains { $0.text.contains(ReleaseInstall.welcome) }
                            && !lines.contains { $0.text.contains(ReleaseInstall.servicePage) }
                    }, "the welcome stayed: \(screen.textOrError())")
            }

            // Each page's skip, or Continue where it has none, until `text` shows (ADR-0236 point 2).
            func walksTheWelcome(to text: String) async throws -> Bool {
                for _ in 0..<6 {
                    let lines = try screen.lines()
                    if lines.contains(where: { $0.text.contains(text) }) { return true }
                    let skip = ["Create Later", "Sign In Later", "Set Up Later"].first { skip in
                        lines.contains { $0.text == skip }
                    }
                    try screen.clicks(skip ?? "Continue")
                    try await Task.sleep(for: .seconds(2))
                }
                return try screen.lines().contains { $0.text.contains(text) }
            }

            // What the welcome says of the first machine; in a macOS guest, that this Mac runs none.
            func firstMachineWords() -> String {
                let lines = (try? screen.lines()) ?? []
                let words = lines.filter {
                    $0.text.contains("virtual machines") || $0.text.contains("without a desktop")
                        || $0.text.contains("background service")
                }
                return words.map(\.text).joined(separator: " ")
            }

            // Page 1's Continue, then the background service's, which registers osmatesd: `osmates status` answers and
            // nothing registered before the second click (ADR-0236 point 5).
            @discardableResult
            func registersFromTheWelcome() async throws -> String {
                let version = try version()
                try screen.clicks("Continue")
                #expect(
                    try await screen.shows(timeout: .seconds(30)) { lines in
                        lines.contains { $0.text.contains(ReleaseInstall.servicePage) }
                    }, "the welcome's service page: \(screen.textOrError())")
                #expect(try !hasTheJob(), "osmatesd registered before Continue")
                try screen.clicks("Continue")
                var status = ""
                #expect(
                    try await environment.eventually(timeout: .seconds(60)) {
                        status = try asUser("\(ReleaseInstall.installed)/Contents/Helpers/osmates status 2>&1 || true")
                        return status.hasPrefix("osmatesd \(version), pid ")
                    }, "\(user)'s osmates status after Continue: \(status)")
                #expect(try !offersRegister(), "Turn On showed: \(screen.textOrError())")
                return status
            }

            // Register's description before ADR-0232, or the turned-off state's title since, which a copy on a read-only
            // volume replaces with the move message.
            func offersRegister() throws -> Bool {
                let lines = try screen.lines()
                return lines.contains { $0.text.contains("Register OSMates") || $0.text.contains(ReleaseInstall.off) }
                    && !lines.contains { $0.text.contains(ReleaseInstall.moveMessage) }
            }

            // A release before ADR-0106 offers Register; a later one registered by itself.
            @discardableResult
            func registers() async throws -> String {
                if try offersRegister() {
                    try screen.clicks(try screen.lines().contains { $0.text == "Turn On" } ? "Turn On" : "Register")
                }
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

            func isABeta() throws -> Bool {
                let channel = "defaults read \(ReleaseInstall.installed)/Contents/Info.plist OSMatesReleaseChannel"
                return try asUser("\(channel) 2>/dev/null || true") == "beta"
            }

            // Settings > Updates' lines once `shown` holds for them.
            func opensUpdates(until shown: ([ScreenText]) -> Bool) async throws -> [ScreenText] {
                try await screen.key("cmd+comma", to: "OSMates")
                #expect(
                    try await screen.shows(timeout: .seconds(30)) { $0.contains { $0.text == "Updates" } },
                    "Settings: \(screen.textOrError())")
                try screen.clicks("Updates")
                var form: [ScreenText] = []
                #expect(
                    try await screen.shows(timeout: .seconds(30)) { lines in
                        form = lines
                        return shown(lines)
                    }, "the Updates pane: \(screen.textOrError())")
                return form
            }

            // A switch in a grouped form shows no text, so the clicks walk left from the form's edge until it is on. A
            // beta's switch is on until the person turns it off, and 0.1.0 takes betas by its channel (ADR-0216).
            func includesBetaVersions() async throws {
                if try isABeta() {
                    return
                }
                let form = try await opensUpdates { lines in
                    lines.contains { $0.text == "Include beta versions" } && lines.contains { $0.text == "Check Now" }
                }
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
                try await dragsTheApp(from: image)
                #expect(
                    try await environment.eventually(timeout: .seconds(180)) {
                        try root(
                            "codesign --verify --deep --strict \(ReleaseInstall.installed) 2>/dev/null && echo valid"
                                + " || true") == "valid"
                    }, "Finder's copy in Applications: \(screen.textOrError())")
            }

            func dragsTheApp(from image: String) async throws {
                try asUser("open '\(image)'")
                #expect(
                    try await environment.eventually(timeout: .seconds(120)) {
                        try root("test -d \(ReleaseInstall.volume)/OSMates.app && echo mounted || true") == "mounted"
                    }, "the disk image did not mount: \(screen.textOrError())")
                try asUser("open \(ReleaseInstall.volume)")
                try await screen.key("cmd+2", to: "Finder")
                var rows: (row: ScreenText, beside: ScreenText)?
                #expect(
                    try await screen.shows(timeout: .seconds(30)) { lines in
                        rows = FinderList.rows(named: "OSMates", beside: "Applications", in: lines)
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
            }

            // Finder asks before it replaces the installed copy, and may then refuse one that runs; its words are
            // returned. Its copy is done once the installed version changes.
            func dragsOverTheInstalledCopy(_ image: String) async throws -> String {
                let before = try version()
                try await dragsTheApp(from: image)
                var said: [ScreenText] = []
                _ = try await screen.shows(timeout: .seconds(60)) { lines in
                    said = lines
                    return lines.contains { $0.text == "Replace" }
                }
                var words = said.filter { $0.text.contains("already exists") }.map(\.text).joined(separator: " ")
                if said.contains(where: { $0.text == "Replace" }) {
                    try screen.clicks("Replace")
                }
                let copied = try await environment.eventually(timeout: .seconds(180)) {
                    try version() != before
                        || screen.lines().contains { $0.text.contains("in use") || $0.text.contains("can’t be") }
                }
                if copied, try version() == before {
                    let lines = try screen.lines()
                    words +=
                        " "
                        + lines.filter { $0.text.contains("in use") || $0.text.contains("can’t be") }
                        .map(\.text).joined(separator: " ")
                    if lines.contains(where: { $0.text == "OK" }) {
                        try screen.clicks("OK")
                    }
                    return words + " Finder did not replace the copy that runs."
                }
                #expect(
                    try await environment.eventually(timeout: .seconds(180)) {
                        try root(
                            "codesign --verify --deep --strict \(ReleaseInstall.installed) 2>/dev/null && echo valid"
                                + " || true") == "valid"
                    }, "Finder's copy over the installed one: \(screen.textOrError())")
                return words + " Finder replaced it."
            }

            // The earlier release from its disk image in Applications, opened and registered.
            func installsAndRegisters(_ dmg: URL) async throws {
                try await dragsToApplications(try downloads(dmg))
                try asUser("diskutil eject \(ReleaseInstall.volume) >/dev/null")
                try asUser("open -a \(ReleaseInstall.installed)")
                try await answersGatekeepersQuestion()
                #expect(try await showsTheLibrary(), "\(dmg.lastPathComponent): \(screen.textOrError())")
                try await registers()
                try await closesTheWelcome()
            }

            // What `osmates status --json` says of osmatesd (ADR-0093 point 15).
            func service() throws -> UpdateSwap.Report.Service {
                try JSONDecoder().decode(
                    UpdateSwap.Report.self,
                    from: Data(asUser("\(ReleaseInstall.installed)/Contents/Helpers/osmates status --json").utf8)
                ).service
            }

            // Nothing holds the update, so the app finishes it without its sheet: osmatesd of `version` from a new
            // process at the same path. Returns whether macOS showed Background Items Added meanwhile.
            func finishesUnseen(from earlier: UpdateSwap.Report.Service, to version: String) async throws -> Bool {
                var background = false
                let asked = try await screen.shows(timeout: .seconds(30)) { lines in
                    background = background || lines.contains { $0.text.contains("Background Items Added") }
                    return lines.contains { $0.text.contains("Finish Updating OSMates") }
                }
                #expect(!asked, "the update asked: \(screen.textOrError())")
                var service: UpdateSwap.Report.Service?
                #expect(
                    try await environment.eventually(timeout: .seconds(120)) {
                        service = try? self.service()
                        return service?.build.version == version
                    }, "osmatesd after the update: \(String(describing: service))")
                #expect(service?.processIdentifier != earlier.processIdentifier, "the earlier osmatesd still runs")
                #expect(service?.application == ReleaseInstall.installed, "\(String(describing: service?.application))")
                let shown = try screen.lines().contains { $0.text.contains("Background Items Added") }
                return background || shown
            }

            // Downloads from port 443 through a dummynet pipe of 1 MB/s, in an anchor the system's pf.conf loads.
            func limitsDownloads(on: Bool) throws {
                if on {
                    try root(
                        "dnctl pipe 1 config bw 8Mbit/s && echo 'dummynet in quick proto tcp from any port 443 to any pipe 1'"
                            + " | pfctl -q -a com.apple/osmates-test -f - && (pfctl -q -E 2>/dev/null; true)")
                } else {
                    try root("pfctl -q -a com.apple/osmates-test -F all; dnctl -q flush; true")
                }
            }

            func info(of name: String, cli: String) throws -> MachineInfo {
                let decoder = PublishedJSON.decoder()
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
