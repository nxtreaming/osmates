import AppKit
import Foundation
import OSMatesDomain
import OSMatesPlatform
import OSMatesTesting
import Testing

// Installs from OSMATES_MACOS_IPSW, a file or `latest`, or with OSMATES_MACOS_BASE runs on a base's clone (ADR-0112).
extension IntegrationTests {
    @Suite(
        .enabled(
            if: MacOSBase.Settings.current.isEnabled,
            "Set OSMATES_MACOS_IPSW, and OSMATES_MACOS_BASE for a base's clone."))
    struct MacOS {
        let environment = IntegrationEnvironment.current

        struct Creation {
            var machine: MachineConfiguration
            var startedAt: Date
        }

        // Two hours for a create with `latest`, which downloads the image the first time, and half an hour for the
        // checks, elements, agent update and clone after it.
        @Test(
            .enabled(
                if: MacOSBase.Settings.current.checksAMachine,
                "Set OSMATES_MACOS_IPSW, and OSMATES_MACOS_BASE for a base's clone."),
            .timeLimit(.minutes(150)))
        func checksMacOS() async throws {
            let environment = try #require(environment)
            let settings = MacOSBase.Settings.current
            let ipsw = try #require(
                settings.ipsw, "OSMATES_MACOS_BASE needs OSMATES_MACOS_IPSW: the base is checked against it")
            let name = "it-macos-\(UUID().uuidString.prefix(8).lowercased())"
            guard let requested = settings.base else {
                // A creation that fails stays under its name.
                defer { environment.remove(name) }
                let creation = try creates(name, from: ipsw, in: environment)
                try checksTheCreation(
                    of: creation, from: try await MacOSBase.image(ipsw, in: environment), in: environment)
                try await runsMacOS(creation.machine, fromABase: false, in: environment)
                return
            }
            let run = try await MacOSBase.run(ipsw, in: environment)
            let (base, manifest) = try MacOSBase.resolve(requested, for: run, in: environment)
            defer { environment.remove(name) }
            let (machine, took) = try MacOSBase.clone(base.name, as: name, in: environment)
            // The suite never starts, writes or snapshots a base, whether its checks pass or not.
            defer {
                let stamps = Result { try MacOSLibrary.stamps(of: base.bundle) }
                #expect(
                    (try? stamps.get()) == manifest.files, "\(base.name)'s files changed during the run: \(stamps)")
            }
            print("macOS: \(manifest.header(clone: name)).")
            print("vm clone took \(took).")
            try await runsMacOS(machine, fromABase: true, in: environment)
        }

        // A base is never started, so its clones share its disk.
        @Test(
            .enabled(if: MacOSBase.Settings.current.makesABase, "Run with make macos-base."), .namesItsSteps,
            .timeLimit(.minutes(150)))
        func makesABase() async throws {
            let started = ContinuousClock.now
            let environment = try #require(environment)
            let ipsw = try #require(MacOSBase.Settings.current.ipsw, "make macos-base needs OSMATES_MACOS_IPSW")
            let run = try await MacOSBase.run(ipsw, in: environment)
            let library = try MacOSLibrary.read(environment)
            let candidates = MacOSBase.candidates(library, for: run, in: environment)
            let name: String
            switch MacOSBaseManifest.choice(for: run, among: candidates) {
            case .success(.reuse(let base)):
                let manifest = try #require(library.base(named: base)?.readableManifest)
                if case .unknown(let reason) = run.image {
                    // Without the newest build, the run cannot tell which base is current.
                    print("macOS: \(manifest.lookupLine(reason)); no base is deleted.")
                } else {
                    library.retain(base, in: environment)
                }
                let took = IntegrationBase.duration((ContinuousClock.now - started).seconds)
                print(
                    "macOS base: \(base) matches this tree, this Mac and macOS \(manifest.madeFrom.version) "
                        + "(\(manifest.inputs.build)) (checked in \(took)).")
                return
            case .success(.refuse(let base, let running)) where running == base:
                Issue.record("\(base) runs, and the suite never stops a base: stop it, then run make macos-base.")
                return
            case .success(.refuse(let base, let clone)):
                Issue.record("\(base) is stale and its clone \(clone) runs: stop \(clone), then run make macos-base.")
                return
            case .success(.make(let base, let replacing)):
                if replacing, let old = candidates.first(where: { $0.name == base }) {
                    // A macOS machine's account is the Mac user's, so one without a manifest may be a person's.
                    guard library.base(named: base)?.manifest != nil else {
                        Issue.record(
                            "\(base) has no manifest: delete it by hand if make macos-base left it, then run it again.")
                        return
                    }
                    print("macOS: \(MacOSBaseManifest.staleLine(base, old.reasons))")
                    environment.delete(base)
                }
                name = base
            case .failure(let failure):
                Issue.record("\(failure); nothing was made.")
                return
            }

            let inputs = try #require(run.inputs)
            let madeFrom = try #require(run.madeFrom)
            let ledger = try #require(StepLedger.current, "makesABase needs the test's .namesItsSteps trait")
            var isBase = false
            // A creation that fails stays under the name the next make macos-base takes.
            defer {
                if !isBase {
                    environment.remove(name)
                }
            }
            let creation = try creates(name, from: ipsw, in: environment)
            ledger.begin("the creation's checks")
            try checksTheCreation(of: creation, from: run.image, in: environment)
            let installed = creation.machine.source?.build ?? "none"
            let why =
                ipsw == "latest"
                ? "the newest image moved during the creation" : "the file's Restore.plist names another build"
            #expect(
                installed == inputs.build,
                "the creation installed build \(installed), the run named \(inputs.build): \(why)")
            guard ledger.end() == 0 else { return }
            let bundle = MachineBundle(library: MacOSLibrary.folder, id: creation.machine.id)
            let manifest = MacOSBaseManifest(
                name: name, madeAt: .now, tree: MacOSLibrary.tree(), inputs: inputs, madeFrom: madeFrom,
                files: try MacOSLibrary.stamps(of: bundle))
            try MacOSLibrary.write(manifest, to: bundle)
            isBase = true
            try MacOSLibrary.read(environment).retain(name, in: environment)
            let files = try FileManager.default.contentsOfDirectory(
                at: bundle.url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
            let size = IntegrationBase.gigabytes(MacOSLibrary.allocatedBytes(of: files))
            Attachment.record(try manifest.encoded(), named: "macos-base.json")
            let took = IntegrationBase.duration((ContinuousClock.now - started).seconds)
            print(
                "macOS base: made \(name) from macOS \(madeFrom.version) (\(inputs.build)) in \(took); it takes \(size)."
            )
        }

        // The base's pins, each other than the Mac that runs the suite (ADR-0125).
        static let pins = MacOSBaseManifest.SetUp.pinnedLocale
        static let localeFlags = [
            "--language", (pins.languages ?? []).joined(separator: ","), "--region", pins.region ?? "",
            "--time-zone", pins.timeZone ?? "", "--keyboard", (pins.keyboards ?? []).joined(separator: ","),
        ]

        // ADR-0080: the account is the Mac's user's, and nothing turns Remote Login on. ADR-0125: the set-up sets the
        // base's language, region, time zone and keyboard.
        func creates(_ name: String, from ipsw: String, in environment: IntegrationEnvironment) throws -> Creation {
            let latest = ipsw == "latest"
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let started = ContinuousClock.now
            let startedAt = Date.now
            let machine = try decoder.decode(
                MachineConfiguration.self,
                from: Data(
                    IntegrationEnvironment.run(
                        environment.cli,
                        ["vm", "create", name, "--image", "macos"] + (latest ? [] : ["--ipsw", ipsw])
                            + ["--password-stdin", "--json"] + Self.localeFlags,
                        input: Self.password + "\n", timeout: .seconds(latest ? 7200 : 2700)
                    ).utf8))
            print("vm create took \(ContinuousClock.now - started).")
            return Creation(machine: machine, startedAt: startedAt)
        }

        // Restore.plist writes "27.2" where the framework's version gives "27.2.0".
        static func sameVersion(_ recorded: String?, _ version: String) -> Bool {
            func parts(_ text: String) -> [Int] {
                var parts = text.split(separator: ".").map { Int($0) ?? -1 }
                while parts.last == 0 { parts.removeLast() }
                return parts
            }
            return recorded.map(parts) == parts(version)
        }

        func checksTheCreation(
            of creation: Creation, from image: MacOSBaseManifest.RunImage, in environment: IntegrationEnvironment
        ) throws {
            let machine = creation.machine
            let name = machine.name
            let user = machine.account.user
            #expect(user == GuestUserName.suggested(from: NSUserName()), "the Mac's user name")
            #expect(!machine.account.enablesRemoteLogin)
            let bundle = MachineBundle(library: IntegrationTests.CloudImages.library, id: machine.id)
            let spec = machine.spec(in: bundle)
            // The machine joins the library once its set-up's worker has exited (ADR-0063, ADR-0080).
            #expect(environment.workers(of: machine.id).isEmpty, "the set-up's worker outlived vm create")
            #expect(machine.operatingSystem == .macOS)
            #expect(machine.display == DisplaySpec(width: 2880, height: 1800, scale: 2), "made for a Retina screen")
            for file in [
                bundle.configuration, bundle.rootDisk, bundle.hardwareModel, bundle.auxiliaryStorage,
                bundle.machineIdentifier,
            ] {
                #expect(FileManager.default.fileExists(atPath: file.path), "missing \(file.lastPathComponent)")
            }
            #expect(!FileManager.default.fileExists(atPath: bundle.seed.path))
            // ADR-0132: the image's version and this Mac's macOS at the installation, which iCloud and a refused start
            // go by.
            let source = try #require(machine.source, "the image source")
            #expect(source.installedOn == SystemHostFacts.system.description, "this Mac's macOS")
            if case .known(let build, let version, _) = image, build == source.build {
                #expect(
                    Self.sameVersion(source.version, version),
                    "the restore image's version: \(source.version ?? "none") against \(version)")
            } else {
                print(
                    "macOS: the run's image is \(image), the creation's \(source.build ?? "none") \(source.version ?? "")"
                )
                #expect(source.version != nil, "the restore image's version")
            }
            // ADR-0125: what the set-up set, which the guest took whole.
            let locale = try #require(source.macOSLocale, "the set-up's locale")
            #expect(locale.languages == Self.pins.languages && locale.region == Self.pins.region)
            #expect(locale.timeZone == Self.pins.timeZone && locale.keyboardLayouts == Self.pins.keyboards)
            #expect(locale.notSet?.isEmpty == true, "the guest did not take \(String(describing: locale.notSet))")
            // ADR-0079: the restore image's minimums stay with the machine, and nothing below them is taken.
            let requirements = try #require(machine.requirements, "the restore image's minimums")
            #expect(requirements.cpuCount >= 2 && requirements.memorySize >= 4 << 30)
            #expect(throws: (any Error).self) {
                try environment.run(environment.cli, "vm", "set", name, "--cpus", String(requirements.cpuCount - 1))
            }

            // The set-up's own boot installed the agent, which answered before the machine joined the library.
            let events = try environment.events(of: spec)
            print("The creation's events:\n" + events.joined(separator: "\n"))
            let connected = events.firstIndex { $0.contains("guest agent ") && $0.hasSuffix(" connected") }
            let joined = events.firstIndex { $0.hasSuffix("  created") }
            #expect(connected != nil && joined != nil && connected! < joined!, "agentConnected before created")
            #expect(!events.contains { $0.contains("stopping") }, "the set-up's stop is the guest's own")
            // Whether Vision readied its model first, and what the set-up's end found of Terminal and Finder's window.
            // `vm logs` reads a worker's log only while its machine runs, so this is the unified log's copy.
            let seconds = Int(Date.now.timeIntervalSince(creation.startedAt).rounded(.up)) + 5
            let workerLog = try IntegrationEnvironment.run(
                URL(filePath: "/usr/bin/log"),
                [
                    "show", "--last", "\(seconds)s", "--style", "compact", "--predicate",
                    "subsystem == \"com.osmates.OSMates\" AND process == \"OSMatesWorker\"",
                ])
            let setUpLines = workerLog.split(separator: "\n").filter {
                $0.contains("set-up") || $0.contains("Text recognition") || $0.contains("Agent.pkg")
                    || $0.contains("Terminal") || $0.contains("Finder") || $0.contains("guest lacks")
            }
            print("The set-up's worker log:\n" + setUpLines.joined(separator: "\n"))
            // The agent answers power/off before launchd ends it, so nothing is pressed (ADR-0073 point 3).
            #expect(!setUpLines.contains { $0.contains("power button") }, "the set-up pressed the power button")
        }

        // The roadmap's criterion and ADR-0002's canary: the documented readers give the base's pins in vm_info of a
        // session with observe alone, and the account reads its keys and the zone without sudo, before and after a
        // restart (ADR-0125).
        func checksTheLocale(of machine: MachineConfiguration, in environment: IntegrationEnvironment) async throws {
            let name = machine.name
            let user = machine.account.user
            let spec = machine.spec(in: MachineBundle(library: IntegrationTests.CloudImages.library, id: machine.id))
            for round in ["after the first start", "after a restart"] {
                if round == "after a restart" {
                    try environment.run(environment.cli, "vm", "stop", name)
                    #expect(
                        try await environment.eventually(timeout: .seconds(120)) {
                            try environment.status(of: spec)?.state == .stopped
                        }, "the stop")
                    try environment.run(environment.cli, "vm", "start", name)
                    #expect(
                        try await environment.eventually(timeout: .seconds(600)) {
                            try environment.screenText(of: name).contains("Finder")
                        }, "the desktop after the restart")
                }
                #expect(
                    try await environment.eventually(timeout: .seconds(60)) {
                        (try? environment.guestOutput(name, options: ["--user", user], "id", "-un")) == user
                    }, "vm exec as \(user) \(round)")
                try environment.run(
                    environment.cli, "agents", "allow", IntegrationEnvironment.runner, "--vm", name, "--scope",
                    "observe", "--for", "24h", "--replace")
                let session = try MCPSession(environment: environment, machine: name, allowing: false)
                let started = ContinuousClock.now
                let info = MCPSession.text(of: try session.call("vm_info", ["vm": name]))
                print("macOS: vm_info with observe took \(ContinuousClock.now - started) \(round).")
                session.close()
                for line in [
                    "Time zone: <guest-data", "Europe/London", "languages <guest-data", "en-US, en-GB",
                    "region <guest-data", "en_GB", "Keyboard: <guest-data", "com.apple.keylayout.Dvorak",
                ] {
                    #expect(info.contains(line), "vm_info \(round) lacks \(line): \(info)")
                }
                let json = try environment.run(environment.cli, "vm", "info", name, "--json")
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let read = try decoder.decode(MachineInfo.self, from: Data(json.utf8)).agent?.locale
                print(
                    "macOS: locale/get \(round): keyboard type \(read?.keyboardType.map(String.init) ?? "none"), "
                        + "kind \(read?.keyboardKind?.rawValue ?? "none").")
                let defaults = { (key: String) in
                    try environment.guestOutput(name, options: ["--user", user], "defaults", "read", "-g", key)
                }
                let languages = try defaults("AppleLanguages").filter { !$0.isWhitespace }
                #expect(languages == #"("en-US","en-GB")"#, "AppleLanguages \(round): \(languages)")
                #expect(try defaults("AppleLocale") == "en_GB", "AppleLocale \(round)")
                let zone = try environment.guestOutput(name, options: ["--user", user], "readlink", "/etc/localtime")
                #expect(zone.hasSuffix("/Europe/London"), "/etc/localtime \(round): \(zone)")
            }
            try environment.allowAgents(on: name)
        }

        // A clone updates its agent at the first connection when the base's is of another build (ADR-0040).
        func runsMacOS(_ machine: MachineConfiguration, fromABase: Bool, in environment: IntegrationEnvironment)
            async throws
        {
            let name = machine.name
            let user = machine.account.user
            let bundle = MachineBundle(library: IntegrationTests.CloudImages.library, id: machine.id)
            let spec = machine.spec(in: bundle)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let starting = ContinuousClock.now
            try environment.run(environment.cli, "vm", "start", name)

            // The account logs in by itself, and the agent answers with nothing typed.
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    (try? environment.guestOutput(name, options: ["--user", user], "id", "-un")) == user
                }, "vm exec as \(user)")
            let loggedIn = try await environment.eventually(timeout: .seconds(600)) {
                try environment.screenText(of: name).contains("Finder")
            }
            #expect(loggedIn, "the desktop did not appear")
            print("macOS: the first desktop showed \(ContinuousClock.now - starting) after vm start.")
            // Finder reopens its windows a few seconds after the desktop, and macOS the apps that ran at the shutdown:
            // the set-up closed Utilities, ended Terminal and gave Finder time to save (ADR-0080 point 10).
            try await Task.sleep(for: .seconds(15))
            let firstLines = try environment.screenLines(of: name)
            let firstScreen = firstLines.map(\.text)
            #expect(!firstScreen.contains { $0.hasSuffix("Utilities") }, "Finder's window: \(firstScreen)")
            #expect(
                !MacScreenText.showsPrompt(of: user, in: MacScreenText.withoutIcons(firstLines)),
                "Terminal's window: \(firstScreen)")

            // ADR-0125: the base's locale, read by an agent with observe alone and by the account, then after a restart.
            try await checksTheLocale(of: machine, in: environment)

            // Remote Login stays off: sshd is not loaded and nothing listens on port 22.
            #expect(try environment.exec(name, ["launchctl", "print", "system/com.openssh.sshd"]).exitCode != 0)
            #expect(try environment.exec(name, ["/usr/bin/nc", "-z", "-G", "2", "127.0.0.1", "22"]).exitCode == 1)
            let installs = try environment.guestOutput(name, "/bin/sh", "-c", Self.postinstalls)
            if fromABase {
                // The worker sends an update again, with no event of its own, after a restart cut it short (ADR-0040).
                let updates = try environment.events(of: spec).count { $0.contains("updating the guest agent from") }
                print(
                    "macOS: the package's postinstall ran \(installs) times, and the clone updated its agent \(updates)."
                )
                #expect((Int(installs) ?? 0) >= 1 + updates, "the base's installation and one per update")
            } else {
                #expect(installs == "1", "one installation")
            }

            // macOS, like Linux, lets only root listen on a vsock port below 1024, which keeps the agent's port.
            let bind = """
                use Socket; socket(S, 40, SOCK_STREAM, 0) or die; \
                print bind(S, pack("CCSLL", 12, 40, 0, 1022, 0xFFFFFFFF)) ? "bound" : "refused";
                """
            let probe = try environment.exec(name, ["perl", "-e", bind], options: ["--user", user])
            #expect(String(decoding: probe.standardOutput, as: UTF8.self) == "refused")

            #expect(try environment.guestOutput(name, "sw_vers", "-productName") == "macOS")
            // ADR-0056: once Remote Login is on, `osmates ssh` gets in, with the host keys of the guest's sshd.
            _ = try environment.guestOutput(name, "launchctl", "enable", "system/com.openssh.sshd")
            _ = try environment.guestOutput(
                name, "launchctl", "bootstrap", "system", "/System/Library/LaunchDaemons/ssh.plist")
            #expect(try environment.osmatesSSHDirectly(name, "sw_vers -productName") == "macOS")
            #expect(try environment.exec(name, ["test", "-f", "/etc/ssh/ssh_host_ed25519_key.pub"]).exitCode == 0)
            try await MacOSForwards.forwards(to: name, environment)
            environment.expectsNoDesktopOrArchitecture(in: name)
            let info = try #require(
                try decoder.decode(
                    MachineInfo.self, from: Data(environment.run(environment.cli, "vm", "info", name, "--json").utf8)
                ).agent?.guest)
            #expect(info.operatingSystem.hasPrefix("macOS "))
            #expect(info.addresses.contains { IPv4Address($0.address) != nil })

            // AG-03: a program streams 1 GiB both ways.
            let gibibyte = try environment.makeGibibyte(named: "\(name).gib")
            defer { try? FileManager.default.removeItem(at: gibibyte.url) }
            #expect(try environment.sha256(of: gibibyte.url, echoedBy: ["/bin/cat"], in: name) == gibibyte.sha256)

            // The set-up quit its Terminal. One canonical line under MAX_CANON (1024) (ADR-0066).
            let screen = MacScreen(
                machine: name, height: try #require(machine.display).height, environment: environment)
            try await screen.opensTerminal(user: user)
            let typed = SeededText.printable(count: 1000, seed: 3501)
            try environment.run(
                environment.cli, "vm", "type", name, "--method", "keys", "cat > /tmp/osmates-typed.txt\\n")
            let started = ContinuousClock.now
            try environment.run(environment.cli, "vm", "type", name, "--method", "keys", typed)
            print("macOS's Terminal took 1000 characters in \(ContinuousClock.now - started).")
            try environment.run(environment.cli, "vm", "key", name, "return", "ctrl+d")
            #expect(
                try await environment.eventually(timeout: .seconds(10)) {
                    try environment.guestOutput(name, "cat", "/tmp/osmates-typed.txt") == typed
                }, "Terminal's cat")

            // AG-06: text in any layout arrives through the signed-in user's clipboard, here in Terminal.
            try environment.run(environment.cli, "vm", "type", name, "--method", "paste", "echo Xin chào")
            #expect(try await environment.eventually { try environment.screenText(of: name).contains("Xin chào") })

            try await scrollsFinderAndSystemSettings(screen)
            try await elementsOnMacOS(screen)
            try await quarantinesWhatComesFromTheGuest(screen, user: user)
            // ADR-0040: an agent of another protocol is replaced with the app's, which OSMates Agent.pkg installs.
            if let variants = IntegrationEnvironment.agentVariants {
                try await updatesKeepingTheGrant(screen, variants: variants)
            }

            // macOS does not tell whether its screen is locked, so nothing is typed until the caller says it is.
            func showsTerminal() throws -> Bool {
                MacScreenText.showsPrompt(of: user, in: try screen.lines())
            }
            try environment.run(environment.cli, "vm", "key", name, "ctrl+cmd+q")
            #expect(try await environment.eventually(timeout: .seconds(60)) { try !showsTerminal() }, "the lock screen")
            // The agent saw the lock screen, so the failure's line says that it is locked (ADR-0104).
            let locked = environment.failure(["vm", "elements", name])
            let lockedWords = [
                "\(name)'s screen is locked with ",
                " signed in, and the guest refuses the request until it is unlocked.",
                "To sign in to \(name): osmates vm sign-in \(name) --locked",
            ]
            #expect(lockedWords.allSatisfy { locked?.contains($0) == true }, "\(locked ?? "it read")")
            let unasked = try environment.run(environment.cli, "vm", "sign-in", name)
            #expect(unasked.hasPrefix("Unverified: Nothing was typed"), "\(unasked)")
            let asked = try environment.run(environment.cli, "vm", "sign-in", name, "--locked")
            #expect(asked.hasPrefix("Unverified: The password was typed"), "\(asked)")
            #expect(try await environment.eventually(timeout: .seconds(60)) { try showsTerminal() }, "the desktop")

            // ADR-0048: a Mac display takes a size at its density, which screenshots show pixel for pixel.
            let resized = try environment.run(environment.cli, "vm", "resize", name, "1600x1000")
            #expect(resized.hasPrefix("Verified: The display shows"), "\(resized)")
            let screenshot = environment.workDirectory.appending(path: "\(name).png")
            defer { try? FileManager.default.removeItem(at: screenshot) }
            try environment.run(environment.cli, "vm", "screenshot", name, "--output", screenshot.path)
            let image = try TestPattern.image(fromPNG: Data(contentsOf: screenshot))
            #expect(image.width == 1600 && image.height == 1000)
            // MG-04: boxes in the screenshot's pixels at the new size.
            let resizedTree = try environment.elements(of: name).tree
            #expect(resizedTree.displayWidth == 1600 && resizedTree.displayHeight == 1000)
            let terminal = try #require(resizedTree.window(of: "Terminal")?.first?.box, "Terminal's window")
            #expect(
                try await environment.eventually(timeout: .seconds(10)) {
                    try environment.reads("\(user)@", inside: terminal, of: name)
                }, "the prompt inside Terminal's \(terminal): \(screen.textOrError())")

            // ADR-0048: the person's pause holds the guest for 30 seconds; its clock is set once it resumes.
            try environment.run(environment.cli, "vm", "pause", name)
            try await Task.sleep(for: .seconds(30))
            try environment.run(environment.cli, "vm", "resume", name)
            #expect(
                try await environment.eventually(timeout: .seconds(10)) {
                    let guestTime = try #require(Double(try environment.guestOutput(name, "date", "+%s")))
                    return abs(guestTime - Date.now.timeIntervalSince1970) < 2
                }, "the guest's clock after the resume")

            try await checksTheShares(of: name, user: user, in: environment)
            try await checksReadinessAndARevert(of: name, in: environment)
            try await checksASuspend(of: name, in: environment)
            try await checksSound(of: machine, in: environment)
            try await checksTheEgress(of: name, in: environment)
            try await checksGuestRequests(of: name, user: user, in: environment)
            // What the clone below is compared with, while the source runs (ADR-0132).
            let identity = try MacIdentity.read(name, in: environment)
            print("macOS: \(name)'s \(identity).")

            let beforeStop = try environment.lastEvent(of: spec)
            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    try environment.status(of: spec)?.state == .stopped
                })
            let stop = try environment.events(of: spec.id.description, after: beforeStop)
            print("The stop's events:\n" + stop.joined(separator: "\n"))
            #expect(stop.contains { $0.hasSuffix("stopping: Asking the guest agent to shut the guest down.") })
            #expect(!stop.contains { $0.contains("Pressing the power button") || $0.contains("power cut") })
            try await growsTheDiskAndItsContainer(of: name, bundle: bundle, in: environment)
            // What the run wrote, before the snapshot below shares its blocks.
            let use = IntegrationBase.diskUse(
                allocated: MacOSLibrary.allocatedBytes(of: [bundle.rootDisk]),
                unshared: fromABase ? MacOSLibrary.unsharedBytes(of: bundle.rootDisk) : nil)
            print("macOS: \(name)'s \(use).")
            // A snapshot keeps the auxiliary storage with the disk.
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "installed")
            let snapshots = try FileManager.default.contentsOfDirectory(
                at: bundle.snapshots, includingPropertiesForKeys: nil)
            #expect(
                snapshots.contains {
                    FileManager.default.fileExists(atPath: SnapshotFiles(url: $0).auxiliaryStorage.path)
                })
            try await cloneIsAllowed(of: name, identity: identity)
        }

        // DV-02, ADR-0082: a share added while the machine runs is at /Volumes/osmates, read and written as the account.
        // When a Mac write's time shows at once, the agent's kqueue test, built for macOS and given in
        // OSMATES_AGENT_TESTS_MACOS, hears a Mac edit there within a second; when the guest keeps times stale, `vm info`
        // says the replay is off once its batches read stale. A save by rename shows in the guest; a workspace goes in
        // and its diff applies on the Mac.
        private func checksTheShares(of name: String, user: String, in environment: IntegrationEnvironment)
            async throws
        {
            let folder = environment.workDirectory.appending(path: "\(name)-share", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appending(path: "a.txt")
            try Data("one\n".utf8).write(to: file)
            try environment.run(
                environment.cli, "vm", "set", name, "--share", "work=\(folder.path(percentEncoded: false))")
            defer { _ = try? environment.run(environment.cli, "vm", "set", name, "--unshare", "work") }
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    (try? environment.guestOutput(name, "ls", "/Volumes/osmates/work"))?.contains("a.txt") == true
                }, "the agent mounted the shares at /Volumes/osmates")
            _ = try environment.guestOutput(
                name, options: ["--user", user], "sh", "-c", "echo guest > /Volumes/osmates/work/guest.txt")
            #expect(try String(contentsOf: folder.appending(path: "guest.txt"), encoding: .utf8) == "guest\n")

            try Data("two, longer\n".utf8).write(to: file)
            let seconds = try WorkspaceFixture.modified(file).tv_sec
            let fresh = try await environment.eventually(timeout: .seconds(1)) {
                (try? environment.guestOutput(name, "stat", "-f", "%m", "/Volumes/osmates/work/a.txt"))
                    == String(seconds)
            }
            print("macOS: the guest read the Mac's new time \(fresh ? "at once" : "late, after more than a second").")

            if !fresh {
                for index in 0..<2 {
                    try await Task.sleep(for: .seconds(1))
                    try Data("stale \(index)\n".utf8).write(to: file)
                }
                #expect(
                    try await environment.eventually(timeout: .seconds(10)) {
                        (try? environment.run(environment.cli, "vm", "info", name))?
                            .contains("no longer reach the guest's watchers") == true
                    }, "vm info says the replay is off on a guest that keeps times stale")
                print("macOS: \(try environment.run(environment.cli, "vm", "info", name))")
            } else if let tests = IntegrationEnvironment.setting("OSMATES_AGENT_TESTS_MACOS") {
                try environment.run(environment.cli, "vm", "copy", tests, "\(name):/private/tmp/agent-tests")
                let ready = "/private/tmp/ready-\(UUID().uuidString.prefix(6))"
                let watcher = Task.detached {
                    try environment.guestOutput(
                        name, "/usr/bin/env", "OSMATES_SHARE_TEST_FILE=/Volumes/osmates/work/a.txt",
                        "OSMATES_SHARE_TEST_READY=\(ready)", "/private/tmp/agent-tests",
                        "share::tests::a_replay_reaches_a_kqueue_watch", "--exact", "--nocapture")
                }
                #expect(
                    try await environment.eventually(timeout: .seconds(20)) {
                        (try? environment.exec(name, ["test", "-e", ready]).exitCode) == 0
                    }, "the kqueue test watches the file")
                let changed = Date.now
                try Data("three\n".utf8).write(to: file)
                let heard = try await watcher.value
                print("macOS kqueue: \(heard)")
                #expect(heard.contains("test result: ok"))
                let at = try #require(
                    heard.firstMatch(of: /at (\d+) ms since 1970/).flatMap { Double($0.1) }, "the watch heard nothing")
                let latency = at / 1000 - changed.timeIntervalSince1970
                print("macOS kqueue: the guest heard the Mac's edit \(Int(latency * 1000)) ms after it.")
                #expect(latency < 1, "a Mac edit reaches a kqueue watch in the guest within a second")
            } else {
                print("macOS: OSMATES_AGENT_TESTS_MACOS is not set; the kqueue check is left out.")
            }

            // NSDocument apps and editors that write safely save by rename: the name gets a new file.
            try Data("saved by rename\n".utf8).write(to: file, options: .atomic)
            let saved = ContinuousClock.now
            let read = try await environment.eventually(timeout: .seconds(30)) {
                (try? environment.guestOutput(name, "cat", "/Volumes/osmates/work/a.txt")) == "saved by rename"
            }
            print(
                "macOS: a save by rename \(read ? "read in the guest after \(ContinuousClock.now - saved)" : "unread")."
            )
            #expect(read, "the guest reads a file the Mac saved by rename")

            let fixture = try WorkspaceFixture(in: environment.workDirectory, small: true)
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            try environment.run(
                environment.cli, "workspace", "push", name, fixture.repository.path(percentEncoded: false))
            _ = try environment.guestOutput(
                name, options: ["--user", user], "sh", "-c", "echo guest >> /Users/\(user)/app/README.md")
            let output = fixture.root.appending(path: "macos.patch").path(percentEncoded: false)
            try environment.run(environment.cli, "workspace", "diff", name, "--output", output)
            let applied = try fixture.applied(output)
            #expect(
                try String(contentsOf: applied.appending(path: "README.md"), encoding: .utf8).hasSuffix("guest\n"))
        }

        // AG-24: the account at the screen, an admin, asks without sudo; a login shell finds the package's link in
        // /usr/local/bin (ADR-0131).
        private func checksGuestRequests(of name: String, user: String, in environment: IntegrationEnvironment)
            async throws
        {
            let link = try environment.guestOutput(name, "/usr/bin/readlink", "/usr/local/bin/osmates-agent")
            #expect(link == GuestAgentPackage.program(for: .macOS), "\(link)")
            try await GuestRequestChecks(
                environment: environment, name: name,
                host: { (["/usr/bin/env", "-i", "/bin/zsh", "-lc", "osmates-agent host \($0)"], ["--user", user]) },
                mark: ["/bin/sh", "-c", "echo here > /Users/Shared/guest-requests-marker && sync"],
                marked: [
                    "/bin/sh", "-c", "test -e /Users/Shared/guest-requests-marker && echo present || echo absent",
                ],
                boot: ["/usr/sbin/sysctl", "-n", "kern.boottime"],
                bootTimeout: .seconds(600),
                // The account logs in by itself; its commands run once it has.
                afterBoot: {
                    let back = try await environment.eventually(timeout: .seconds(300)) {
                        (try? environment.guestOutput(name, options: ["--user", user], "id", "-un")) == user
                    }
                    #expect(back, "vm exec as \(user) after the boot")
                }
            ).checks(snapshot: "guest-requests")
        }

        // ADR-0078: the start reports the guest's network and clock, and a revert to memory is connected again within
        // 15 s without a verdict of no internet on the way. Decision 2 moves macOS guests to a network of their
        // worker's own only once this passes.
        private func checksReadinessAndARevert(of name: String, in environment: IntegrationEnvironment) async throws {
            try await environment.stopsAndWaits(name)
            let started = try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            print("macOS started:\n\(started)")
            #expect(started.contains("Network: connected."), "\(started)")
            #expect(started.contains("Clock: set;"), "\(started)")
            let before = try addresses(of: name, in: environment)

            let clock = ContinuousClock()
            let saving = clock.now
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "nw-warm", "--memory")
            let saved = clock.now - saving
            let mark = try environment.lastEvent(of: name)
            let reverting = clock.now
            try environment.run(environment.cli, "snapshot", "revert", name, "nw-warm")
            let reverted = ContinuousClock.now
            // WE-03 part 4 reports them; Virtualization.framework's save and restore are Apple's (ADR-0064 point 23).
            print("macOS's snapshot with memory took \(saved), its revert \(reverted - reverting).")
            let connected = try await environment.eventually(timeout: .seconds(15)) {
                try environment.event("the guest's network: connected", of: name, after: mark) != nil
            }
            let events = try environment.events(of: name, after: mark)
            print(
                "macOS was connected \(ContinuousClock.now - reverted) after the revert; before \(before), now \(try addresses(of: name, in: environment))."
            )
            #expect(connected, "\(events)")
            #expect(!events.contains { $0.contains(/the guest's network: no (internet|name service)/) }, "\(events)")
            if VirtualizationNAT.path(for: .macOS) == .workerNetwork, let old = before.first {
                let new = try #require(try addresses(of: name, in: environment).first)
                #expect(new.split(separator: ".").prefix(3) != old.split(separator: ".").prefix(3), "\(old), \(new)")
            }
            try environment.run(environment.cli, "snapshot", "delete", name, "nw-warm")
        }

        // WE-03 part 3: `saveMachineStateTo` suspends the machine, through `vm suspend` and its worker's quit, and `vm
        // start` resumes it where it was with its clock set (ADR-0064).
        private func checksASuspend(of name: String, in environment: IntegrationEnvironment) async throws {
            // Not kern.boottime, which the agent's clock step at the resume moves with the clock.
            let boot = try environment.guestOutput(name, "sysctl", "-n", "kern.bootsessionuuid")
            let suspended = try environment.run(environment.cli, "vm", "suspend", name)
            print("macOS suspended:\n\(suspended)")
            #expect(suspended.contains("Suspended \(name)"), "\(suspended)")
            #expect(try environment.info(of: name).status.state == .suspended)
            let mark = try environment.lastEvent(of: name)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            #expect(
                try environment.guestOutput(name, "sysctl", "-n", "kern.bootsessionuuid") == boot, "resumed, not booted"
            )
            #expect(try environment.event("resumed from memory saved", of: name, after: mark) != nil)
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    let guestTime = try #require(Double(try environment.guestOutput(name, "date", "+%s")))
                    return abs(guestTime - Date.now.timeIntervalSince1970) < 2
                }, "the guest's clock after the resume")

            // Under the Suspend choice, without a question (ADR-0091).
            try await QuitChoiceDefault.with(QuitChoiceDefault.suspend, in: environment) {
                let worker = try #require(try environment.info(of: name).status.workerProcessIdentifier)
                #expect(NSRunningApplication(processIdentifier: worker)?.terminate() == true)
                #expect(
                    try await environment.eventually(timeout: .seconds(180)) {
                        try environment.info(of: name).status.state == .suspended
                    }, "the worker's quit suspends")
            }
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            #expect(
                try environment.guestOutput(name, "sysctl", "-n", "kern.bootsessionuuid") == boot,
                "resumed after the quit")
        }

        private func addresses(of name: String, in environment: IntegrationEnvironment) throws -> [String] {
            (try environment.info(of: name).agent?.guest?.addresses ?? []).map(\.address).filter {
                IPv4Address($0) != nil
            }
        }

        static let password = "osmates-test"
        static let postinstalls =
            "grep -c 'Executing script \"postinstall\" in .*com.osmates.agent' /var/log/install.log || true"
    }
}
