import CoreGraphics
import Foundation
import ImageIO
import OSMatesApplication
import OSMatesDomain
import Synchronization
import Testing

// Desktop machines for computer use, one guest at a time, each deleted at its end (ADR-0136). Xfce on X11 and GNOME on
// Ubuntu 26.04 are product rows, made from the catalog with no step by hand (ADR-0234); KDE Plasma on Fedora 44, on
// Wayland, is made through its user-data fixture, and a Wayland desktop that keeps its mode is a known issue with what
// was measured. Omarchy installs from its ISO, also from the catalog with no step by hand (ADR-0156). The catalog's
// desktops play and record from their first start (ADR-0144). The MCP rows read the screen and click and type in the
// guest only, never on the Mac.
extension IntegrationTests {
    @Suite(.serialized) struct LinuxDesktop {
        let environment = IntegrationEnvironment.current

        static let fixtures = URL(filePath: #filePath).deletingLastPathComponent().appending(
            path: "Fixtures", directoryHint: .isDirectory)
        static let account = "osmates"
        // A desktop's account takes one, which unlocks its screen (ADR-0215).
        static let password = "osmates-desktop"
        static let activeSession = "loginctl show-session \"$(loginctl show-seat seat0 -p ActiveSession --value)\""

        static var decoder: JSONDecoder {
            let decoder = PublishedJSON.decoder()
            return decoder
        }

        struct Created {
            var machine: MachineDetails
            var steps: [CreationStep]
            var seconds: Double
            var setUpWorkerFound: Bool
            var windows: Int
        }

        final class Finished: Sendable {
            private let value = Mutex(false)

            var isSet: Bool { value.withLock { $0 } }

            func set() {
                value.withLock { $0 = true }
            }
        }

        // `vm create` in a task of its own while the library's listing gives the creation's steps and the install
        // worker's windows on the Mac's screen. A failed creation deletes its staging bundle, so its console is
        // copied every 10 s and attached when the creation fails. A password goes on standard input.
        func create(
            _ arguments: [String], name: String, password: String? = nil, timeout: Duration,
            in environment: IntegrationEnvironment
        ) async throws -> Created {
            let started = ContinuousClock.now
            let finished = Finished()
            let creating = Task.detached {
                defer { finished.set() }
                return try IntegrationEnvironment.run(
                    environment.cli,
                    ["vm", "create", name, "--json"] + arguments + (password == nil ? [] : ["--password-stdin"]),
                    input: password.map { $0 + "\n" }, timeout: timeout)
            }
            var steps: [CreationStep] = []
            var setUpWorkerFound = false
            var windows = 0
            var bundles: [MachineBundle] = []
            var console = Data()
            var polls = 0
            // The staging bundle becomes the machine's own as the creation finishes.
            func keepTheConsole() {
                for bundle in bundles {
                    if let read = try? Data(contentsOf: bundle.serialLog), !read.isEmpty {
                        console = read
                        return
                    }
                }
            }
            while !finished.isSet {
                if let creation = try? environment.listing().creations.first(where: { $0.name == name }),
                    case .inProgress(let step, _) = creation.state
                {
                    if steps.last != step {
                        steps.append(step)
                    }
                    let library = IntegrationTests.CloudImages.library
                    let staging = library.appending(path: ".\(creation.id).creating", directoryHint: .isDirectory)
                    bundles = [MachineBundle(library: library, id: creation.id), MachineBundle(url: staging)]
                    for worker in environment.workers(of: creation.id) {
                        if case .installingDesktop = step {
                            setUpWorkerFound = true
                        }
                        windows = max(windows, IntegrationTests.StartAtLogin.windows(of: worker))
                    }
                }
                if polls % 10 == 0 {
                    keepTheConsole()
                }
                polls += 1
                try await Task.sleep(for: .seconds(1))
            }
            let json: String
            do {
                json = try await creating.value
            } catch {
                keepTheConsole()
                let seconds = (ContinuousClock.now - started).components.seconds
                let text = String(decoding: console, as: UTF8.self)
                Attachment.record(text, named: "\(name)-creation-console.txt")
                print("\(name)'s creation failed after \(seconds) s at \(steps.last.map(\.description) ?? "no step"):")
                print(text.isEmpty ? "no console was read" : text.suffix(4000))
                throw error
            }
            let machine = try Self.decoder.decode(MachineDetails.self, from: Data(json.utf8))
            let seconds = Double((ContinuousClock.now - started).components.seconds)
            // The listing is read once a second and the last steps can come in less; the job keeps each of them.
            let job = try Self.decoder.decode(
                [JobStatus].self, from: Data(environment.run(environment.cli, "job", "list", "--json").utf8)
            ).last { ($0.kind == .createMachine || $0.kind == .resumeCreation) && $0.machine == name }
            if let kept = job?.creationSteps {
                steps = kept
            }
            return Created(
                machine: machine, steps: steps, seconds: seconds, setUpWorkerFound: setUpWorkerFound, windows: windows)
        }

        func screenshot(of name: String, in environment: IntegrationEnvironment) throws -> CGImage {
            let file = environment.workDirectory.appending(path: "\(name).png")
            try environment.run(environment.cli, "vm", "screenshot", name, "--output", file.path)
            let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
            return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        }

        // Most pixels of the outer `columns` on both sides are not black: the desktop reaches the edges, without a
        // pillarbox around a smaller mode.
        static func edgesDrawn(_ image: CGImage, columns: Int = 8) -> Bool {
            let (width, height) = (image.width, image.height)
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            guard
                let context = CGContext(
                    data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            var drawn = 0
            for y in 0..<height {
                for x in Array(0..<columns) + Array((width - columns)..<width) {
                    let index = (y * width + x) * 4
                    if pixels[index] > 8 || pixels[index + 1] > 8 || pixels[index + 2] > 8 {
                        drawn += 1
                    }
                }
            }
            return drawn * 10 >= height * columns * 2 * 9
        }

        // OSMATES_LINUX_DESKTOP_KEEP=1 keeps a stopped machine for raw AT-SPI inspection.
        // Delete it manually after inspection.
        func release(_ name: String, row: String, in environment: IntegrationEnvironment) {
            guard ProcessInfo.processInfo.environment["OSMATES_LINUX_DESKTOP_KEEP"] == "1" else {
                environment.remove(name)
                return
            }
            _ = try? environment.run(environment.cli, "vm", "stop", name)
            print("Desktop accessibility \(row) kept \(name)")
        }

        func guest(_ name: String, _ script: String, in environment: IntegrationEnvironment) throws -> String {
            try environment.guestOutput(name, "sh", "-c", script)
        }

        // The creation's password, which the screen takes and SSH refuses (ADR-0215).
        func checkThePassword(of name: String, in environment: IntegrationEnvironment) throws {
            #expect(try guest(name, "passwd -S \(Self.account) | cut -d' ' -f2", in: environment) == "P")
            let hash = "getent shadow \(Self.account) | cut -d: -f2 | cut -d'$' -f1-3"
            #expect(try guest(name, hash, in: environment) == "$6$rounds=\(LinuxPassword.rounds)")
            try environment.checkSSHRefusesPasswords(name)
        }

        func desktop(_ name: String, _ script: String, in environment: IntegrationEnvironment) throws -> String {
            try environment.guestOutput(name, options: ["--desktop"], "sh", "-c", script)
        }

        // ADR-0057's one output per display; with `scale`, ADR-0226's scale from the first sign-in.
        func checkTheOutputs(of name: String, scale: Int?, in environment: IntegrationEnvironment) async throws {
            let others = try guest(
                name, "ls -d /sys/class/drm/card*-* | grep -v -- -Virtual- | xargs -r -n 1 basename", in: environment)
            #expect(others.isEmpty, "outputs beside the GPU's: \(others)")
            guard let scale else { return }
            let placed = try await environment.eventually(timeout: .seconds(60)) {
                try environment.info(of: name).displays?.displays.first?.place?.scale == Double(scale)
            }
            #expect(placed, "\(String(describing: try? environment.info(of: name).displays))")
        }

        // MARK: - Xfce on X11

        @Test(.timeLimit(.minutes(60))) func xfce() async throws {
            let environment = try #require(environment)
            let name = "desktop-xfce-\(UUID().uuidString.prefix(6).lowercased())"
            defer { release(name, row: "xfce", in: environment) }
            let created = try await create(
                [
                    "--image", "debian-13-desktop", "--user", Self.account, "--memory", "4G", "--user-data",
                    Self.fixtures.appending(path: "desktop-zenity.yaml").path,
                ] + IntegrationEnvironment.linuxDesktopEngineArguments, name: name, password: Self.password,
                timeout: .seconds(2700), in: environment)
            print("Linux desktop Xfce creation: \(created.seconds) s, steps \(created.steps.map(\.description))")
            let machine = created.machine
            #expect(machine.source?.image == "debian-13-desktop")
            #expect(machine.engine == IntegrationEnvironment.linuxDesktopEngine)
            #expect(machine.display == DisplaySpec(width: 1280, height: 800))
            #expect(created.setUpWorkerFound, "the set-up's worker, looked for while the desktop installs")
            #expect(created.windows == 0, "the set-up's worker opens no window")
            #expect(created.steps.contains(.installingDesktop(fraction: 1)), "\(created.steps)")
            // finishing lasts less than one sample; the unit tests prove the order through it.
            #expect(
                [CreationStep.finishing, .installingDesktop(fraction: 1)].contains(created.steps.last),
                "\(created.steps)")
            #expect(created.seconds < 15 * 60, "with the image cached")
            let info = try environment.info(of: name)
            #expect(info.status.state == .stopped)
            #expect(try #require(info.disk).allocated < 4_000_000_000, "\(String(describing: info.disk))")

            let started = ContinuousClock.now
            try environment.run(environment.cli, "vm", "start", name, "--no-window", "--wait", "agent")
            let signedIn = try await environment.eventually(timeout: .seconds(90)) {
                try environment.info(of: name).agent?.session?.user == Self.account
            }
            #expect(signedIn, "the account's session within 90 s")
            print(
                "Linux desktop Xfce start to the account's session: \((ContinuousClock.now - started).components.seconds) s"
            )
            try checkTheSession(of: name, in: environment)
            try await checkTheOutputs(of: name, scale: nil, in: environment)
            try checkThePassword(of: name, in: environment)
            #expect(
                try guest(name, "dpkg-query -W -f='${Status}' light-locker", in: environment) == "install ok installed")
            try await checkSound(of: name, in: environment)
            try await checkTheAgentAtTheScreen(of: name, in: environment)
            try await checkTheAccessibilityBus(of: name, in: environment)
            try await checkTheTree(of: name, in: environment)
            try await checkLockAndLogOut(of: name, in: environment)
            try await checkResize(of: name, in: environment)
            try await environment.stopsAndWaits(name)
            try environment.run(environment.cli, "vm", "start", name, "--no-window", "--wait", "agent")
            #expect(
                try await environment.eventually(timeout: .seconds(90)) {
                    try desktop(name, "xrandr --current | head -1", in: environment).contains("current 1600 x 900")
                }, "back at 1600 x 900 after a stop and a start")
            try await environment.stopsAndWaits(name)

            let run = try environment.run(environment.cli, "run", "--desktop", name, "--", "id", "-un")
            #expect(run.split(separator: "\n").contains(Substring(Self.account)), "\(run)")
        }

        func checkTheSession(of name: String, in environment: IntegrationEnvironment) throws {
            let session = try guest(
                name,
                "\(Self.activeSession) -p Type -p Class -p Name",
                in: environment)
            #expect(session.contains("Type=x11") && session.contains("Class=user"), "\(session)")
            #expect(try guest(name, "getent shadow \(Self.account) | cut -d: -f2", in: environment) == "*")
            let unit = try guest(name, "journalctl -b -u osmates-desktop-setup.service --no-pager", in: environment)
            #expect(unit.contains("skipped, unmet condition check"), "\(unit)")
            #expect(
                try guest(name, "journalctl -b --no-pager | grep -c 'ordering cycle' || true", in: environment) == "0")
            let cloudInit = try guest(
                name, "timeout 120 cloud-init status --wait | sed -n 's/^status: //p'", in: environment)
            #expect(cloudInit == "done", "\(cloudInit)")
            let lockers = try guest(
                name,
                "dpkg-query -W -f='${Package} ${Status}\\n' light-locker xfce4-screensaver xscreensaver "
                    + "mate-screensaver 2>/dev/null | grep -c 'install ok installed' || true", in: environment)
            #expect(lockers == "0")
            #expect(
                try guest(
                    name, "pgrep -c -f '[l]ight-locker|[x]fce4-screensaver|[x]screensaver' || true", in: environment)
                    == "0")
            let xset = try desktop(name, "xset q", in: environment)
            #expect(xset.contains("timeout:  0") && xset.contains("DPMS is Disabled"), "\(xset)")
            #expect(try guest(name, "systemctl is-enabled suspend.target || true", in: environment) == "masked")
            let suspend = try guest(
                name,
                "busctl call org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager CanSuspend",
                in: environment)
            #expect(suspend.contains("\"no\""), "\(suspend)")
            #expect(try guest(name, "systemctl is-enabled apt-daily.timer || true", in: environment) == "enabled")
        }

        func checkTheAgentAtTheScreen(of name: String, in environment: IntegrationEnvironment) async throws {
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }
            #expect(try await screenFinds("Applications", on: name, session: session, in: environment) != nil)
            _ = try await checkTheDialog(on: name, session: session, in: environment)

            let who = try desktop(name, "id -un; echo $DISPLAY", in: environment)
            #expect(who == "\(Self.account)\n:0", "\(who)")
            let root = environment.failure(["vm", "exec", name, "--desktop", "--user", "root", "--", "true"])
            #expect(root?.contains(Self.account) == true, "\(root ?? "it ran")")
            _ = try guest(name, "systemctl stop lightdm", in: environment)
            let nobody = environment.failure(["vm", "exec", name, "--desktop", "--", "true"])
            #expect(nobody?.contains("Nobody is signed in") == true, "\(nobody ?? "it ran")")
            _ = try guest(name, "systemctl start lightdm", in: environment)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.info(of: name).agent?.session?.user == Self.account
                })
        }

        // zenity's entry as an agent works it over `osmates mcp`. With `typingFirst`, the answer is whether keys typed
        // before any click reached it; Select All then replaces them.
        func checkTheDialog(
            on name: String, typingFirst: Bool = false, session: MCPSession, in environment: IntegrationEnvironment
        ) async throws -> Bool? {
            let (prompt, typed, early) = ("lab3 click and type", "hello from lab3", "typed before a click")
            let started = try session.call(
                "vm_exec",
                [
                    "vm": name, "desktop": true, "background": true,
                    "argv": ["zenity", "--entry", "--title", "LAB3", "--text", prompt],
                ])
            let job = try #require(
                (started["structuredContent"] as? [String: Any])?["job"] as? String, "\(MCPSession.text(of: started))")
            _ = try session.call("screen_wait", ["vm": name, "until": "changed", "timeout_seconds": 10])
            guard let shown = try await screenFinds(prompt, on: name, session: session, in: environment) else {
                Issue.record("the dialog's prompt on the screen")
                environment.keepTheScreen(of: name, as: "dialog-prompt")
                let status = try session.call("job_status", ["job": job, "wait_seconds": 1])
                let output = try session.call("job_output", ["job": job])
                Attachment.record(
                    "\(MCPSession.text(of: status))\n\(MCPSession.text(of: output))", named: "\(name)-zenity-job.txt")
                return nil
            }
            let inTheDialog: (CGRect) -> Bool = { $0.midY > shown.maxY }
            var keysWithoutAClick: Bool?
            if typingFirst {
                _ = try session.call("type_text", ["vm": name, "text": early])
                keysWithoutAClick =
                    try await screenLine(early, on: name, session: session, in: environment, where: inTheDialog) != nil
            }
            try act(session, name, ["action": "left_click", "coordinate": [shown.midX, shown.maxY + 30]])
            try act(session, name, ["action": "key", "text": "ctrl+a"])
            _ = try session.call("type_text", ["vm": name, "text": typed])
            #expect(
                try await screenLine(typed, on: name, session: session, in: environment, where: inTheDialog) != nil,
                "the typed text in the entry")
            guard try await click("OK", on: name, session: session, in: environment, where: inTheDialog) else {
                Issue.record("the dialog's OK on the screen")
                return keysWithoutAClick
            }
            let output = try await jobOutput(job, session: session, in: environment)
            #expect(output.contains(typed) && !output.contains(early), "\(output)")
            return keysWithoutAClick
        }

        func act(_ session: MCPSession, _ name: String, _ action: [String: Any]) throws {
            let result = try session.call("input_actions", ["vm": name, "actions": [action]])
            #expect(result["isError"] as? Bool != true, "\(result)")
        }

        // A click on `word` in the first line that holds it, at the word's share of the line's characters: OCR may read
        // neighbours, such as the panel's clock and the account's name or two buttons, as one line.
        func click(
            _ word: String, on name: String, session: MCPSession, in environment: IntegrationEnvironment,
            where accepted: (CGRect) -> Bool = { _ in true }
        ) async throws -> Bool {
            guard
                let line = try await screenLine(
                    word, on: name, session: session, in: environment, where: accepted, wholeWord: true),
                case let words = Self.ocrGlyphs(line.words),
                let range = Self.wordRange(of: Self.ocrGlyphs(word), in: words)
            else { return false }
            let start = words.distance(from: words.startIndex, to: range.lowerBound)
            let middle = (Double(start) + Double(word.count) / 2) / Double(words.count)
            try act(
                session, name,
                ["action": "left_click", "coordinate": [line.box.minX + line.box.width * middle, line.box.midY]])
            return true
        }

        // The box of the first line that holds `text`, within 30 seconds.
        func screenFinds(
            _ text: String, on name: String, session: MCPSession, in environment: IntegrationEnvironment
        ) async throws -> CGRect? {
            try await screenLine(text, on: name, session: session, in: environment)?.box
        }

        // Vision reads a sans-serif l and I alike; 1 and | go with them, and case is folded.
        static func ocrGlyphs(_ text: String) -> String {
            String(text.map { "Il1|".contains($0) ? "l" : $0 }).lowercased()
        }

        // `word` where no letter or digit adjoins it, so that a folded OK is not the ok of a longer word.
        static func wordRange(of word: String, in line: String) -> Range<String.Index>? {
            var from = line.startIndex
            while let range = line.range(of: word, range: from..<line.endIndex) {
                let before = range.lowerBound == line.startIndex ? nil : line[line.index(before: range.lowerBound)]
                let after = range.upperBound == line.endIndex ? nil : line[range.upperBound]
                if ![before, after].contains(where: { $0?.isLetter == true || $0?.isNumber == true }) { return range }
                from = line.index(after: range.lowerBound)
            }
            return nil
        }

        func screenLine(
            _ text: String, on name: String, session: MCPSession, in environment: IntegrationEnvironment,
            where accepted: (CGRect) -> Bool = { _ in true }, wholeWord: Bool = false
        ) async throws -> (words: String, box: CGRect)? {
            var found: (words: String, box: CGRect)?
            _ = try await environment.eventually(timeout: .seconds(30)) {
                let read = try session.call("screen_text", ["vm": name])
                let lines =
                    ((read["structuredContent"] as? [String: Any])?["lines"] as? [String: Any])?["guestData"]
                    as? [[String: Any]] ?? []
                for line in lines {
                    guard let words = line["text"] as? String,
                        case let folded = Self.ocrGlyphs(words), case let wanted = Self.ocrGlyphs(text),
                        wholeWord ? Self.wordRange(of: wanted, in: folded) != nil : folded.contains(wanted),
                        let box = line["box"] as? [Double], box.count == 4
                    else { continue }
                    let rect = CGRect(x: box[0], y: box[1], width: box[2] - box[0], height: box[3] - box[1])
                    guard accepted(rect) else { continue }
                    found = (words, rect)
                    return true
                }
                return false
            }
            return found
        }

        func jobOutput(_ job: String, session: MCPSession, in environment: IntegrationEnvironment) async throws
            -> String
        {
            var output = ""
            _ = try await environment.eventually(timeout: .seconds(30)) {
                let status = try session.call("job_status", ["job": job, "wait_seconds": 5])
                let state = (status["structuredContent"] as? [String: Any])?["state"] as? String
                guard state != "running" else { return false }
                output = MCPSession.text(of: try session.call("job_output", ["job": job]))
                return true
            }
            return output
        }

        // IsEnabled, and the registry's applications as the session's user reads them over the bus's address.
        func checkTheAccessibilityBus(of name: String, in environment: IntegrationEnvironment) async throws {
            // The session's autostart sets IsEnabled after the panel and xfdesktop start, after the host sees the sign-in.
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    (try? desktop(
                        name, "busctl --user get-property org.a11y.Bus /org/a11y/bus org.a11y.Status IsEnabled",
                        in: environment)) == "b true"
                }, "IsEnabled")
            let names = """
                address=$(busctl --user call org.a11y.Bus /org/a11y/bus org.a11y.Bus GetAddress | sed 's/^s "//; s/"$//')
                set -- $(busctl --address="$address" call org.a11y.atspi.Registry /org/a11y/atspi/accessible/root \\
                    org.a11y.atspi.Accessible GetChildren | tr -d '"')
                echo "children $2"
                shift 2
                while [ $# -ge 2 ]; do
                    busctl --address="$address" get-property "$1" "$2" org.a11y.atspi.Accessible Name 2>/dev/null || true
                    shift 2
                done
                """
            var applications = ""
            _ = try await environment.eventually(timeout: .seconds(30)) {
                applications = (try? desktop(name, names, in: environment)) ?? ""
                return applications.contains("xfce4-panel") && applications.contains("xfdesktop")
            }
            #expect(!applications.hasPrefix("children 0"), "the registry lists applications: \(applications)")
            #expect(applications.contains("xfce4-panel") && applications.contains("xfdesktop"), "\(applications)")
            _ = try environment.detach(name, ["firefox-esr"], options: ["--desktop"])
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try desktop(name, names, in: environment).lowercased().contains("firefox")
                }, "Firefox on the bus")
            _ = try? guest(name, "pkill -f firefox-esr", in: environment)
        }

        func checkLockAndLogOut(of name: String, in environment: IntegrationEnvironment) async throws {
            try environment.run(environment.cli, "vm", "key", name, "ctrl+alt+l")
            try await checkStillUnlocked(name, after: "ctrl+alt+l", in: environment)
            try await lockFromTheUserMenu(of: name, in: environment)
            try await checkStillUnlocked(name, after: "the user menu's Lock Screen", in: environment)

            _ = try environment.detach(name, ["xfce4-session-logout", "--logout"], options: ["--desktop"])
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try environment.run(environment.cli, "vm", "info", name).contains("the login screen shows")
                })
            let refused = environment.failure(["vm", "exec", name, "--desktop", "--", "id", "-un"])
            #expect(refused?.contains("signs in by itself at its next start") == true, "\(refused ?? "it ran")")
            // The login screen stays until a restart (ADR-0146).
            let greeter = environment.failure(["vm", "elements", name])
            #expect(
                greeter?.contains("Restart the machine: its desktop signs in by itself") == true,
                "\(greeter ?? "it read")")
            let pending = try Self.decoder.decode(
                DisplayResizeResult.self,
                from: Data(environment.run(environment.cli, "vm", "resize", name, "1440x900", "--json").utf8))
            #expect(pending.outcome == .pending(reason: .noDesktop), "\(pending)")
            _ = try guest(name, "systemctl restart lightdm", in: environment)
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try desktop(name, "xrandr --current | head -1", in: environment).contains("current 1440 x 900")
                }, "the waiting resize ran at the sign-in")
            try environment.run(environment.cli, "vm", "resize", name, "1280x800")
        }

        func checkStillUnlocked(_ name: String, after lock: String, in environment: IntegrationEnvironment)
            async throws
        {
            try await Task.sleep(for: .seconds(30))
            let locked = try guest(
                name, "\(Self.activeSession) -p LockedHint",
                in: environment)
            #expect(locked == "LockedHint=no", "\(lock): \(locked)")
            #expect(try environment.screenText(of: name).contains("Applications"), "\(lock)")
        }

        // The panel's user menu, opened by the account's name as an agent finds it.
        func lockFromTheUserMenu(of name: String, in environment: IntegrationEnvironment) async throws {
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }
            guard try await click(Self.account, on: name, session: session, in: environment, where: { $0.midY < 40 })
            else {
                Issue.record("the account's name in the panel")
                return
            }
            let lock = try await screenFinds("Lock Screen", on: name, session: session, in: environment)
            print("Linux desktop Xfce user menu: \(try environment.screenText(of: name))")
            guard let lock else {
                Issue.record("Lock Screen in the user menu")
                try environment.run(environment.cli, "vm", "key", name, "esc")
                return
            }
            try act(session, name, ["action": "left_click", "coordinate": [lock.midX, lock.midY]])
        }

        func checkResize(of name: String, in environment: IntegrationEnvironment) async throws {
            let started = ContinuousClock.now
            let shown = try Self.decoder.decode(
                DisplayResizeResult.self,
                from: Data(environment.run(environment.cli, "vm", "resize", name, "1600x900", "--json").utf8))
            #expect(shown.outcome == .shown, "\(shown)")
            #expect(ContinuousClock.now - started < .seconds(5))
            #expect(try desktop(name, "xrandr --current | head -1", in: environment).contains("current 1600 x 900"))
            let shot = try screenshot(of: name, in: environment)
            #expect(shot.width == 1600 && shot.height == 900)
            #expect(Self.edgesDrawn(shot), "the desktop reaches both edges")
            #expect(try environment.screenText(of: name).contains("Applications"))
            try await Task.sleep(for: .seconds(10))
            #expect(try desktop(name, "xrandr --current | head -1", in: environment).contains("current 1600 x 900"))
            let odd = environment.failure(["vm", "resize", name, "1603x900"])
            #expect(odd?.contains("in steps of 8") == true, "\(odd ?? "it took 1603")")
        }

        // MARK: - Omarchy from its ISO

        // The catalog's Omarchy at its minimums: the ISO installs itself in a worker without a window, the account
        // signs in to Hyprland by itself, the clipboard is shared, and the agent stops it (ADR-0156).
        @Test(.timeLimit(.minutes(90))) func omarchy() async throws {
            let environment = try #require(environment)
            let name = "om-\(UUID().uuidString.prefix(6).lowercased())"
            defer { release(name, row: "omarchy", in: environment) }
            let created = try await create(
                ["--image", "omarchy", "--user", Self.account, "--memory", "4G", "--disk", "32G"]
                    + IntegrationEnvironment.linuxDesktopEngineArguments,
                name: name, password: Self.password, timeout: .seconds(3600), in: environment)
            print("Linux desktop Omarchy creation: \(created.seconds) s, steps \(created.steps.map(\.description))")
            let machine = created.machine
            #expect(machine.source?.image == "omarchy")
            #expect(machine.engine == IntegrationEnvironment.linuxDesktopEngine)
            #expect(machine.memorySize == 4 << 30 && machine.diskSize == 32 << 30)
            #expect(machine.display == DisplaySpec(width: 2880, height: 1800, scale: 2))
            #expect(machine.clipboard == .both)
            #expect(created.setUpWorkerFound, "the install worker, looked for while the desktop installs")
            #expect(created.windows == 0, "the install worker opens no window")
            #expect(created.steps.contains(.installingDesktop(fraction: 1)), "\(created.steps)")
            #expect(try environment.info(of: name).status.state == .stopped)

            let started = ContinuousClock.now
            try environment.run(environment.cli, "vm", "start", name, "--no-window", "--wait", "agent")
            let signedIn = try await environment.eventually(timeout: .seconds(90)) {
                try environment.info(of: name).agent?.session?.user == Self.account
            }
            #expect(signedIn, "the account's session within 90 s")
            print(
                "Linux desktop Omarchy start to the account's session: "
                    + "\((ContinuousClock.now - started).components.seconds) s")
            let seat = try guest(name, "\(Self.activeSession) -p Type -p Name", in: environment)
            #expect(seat.contains("Type=wayland") && seat.contains("Name=\(Self.account)"), "\(seat)")
            #expect(try desktop(name, "hyprctl version >/dev/null && echo Hyprland", in: environment) == "Hyprland")
            try await checkTheOutputs(of: name, scale: 2, in: environment)
            try await checkSound(of: name, in: environment)
            #expect(try guest(name, "passwd -S root | cut -d' ' -f2", in: environment) == "L")
            try checkThePassword(of: name, in: environment)
            #expect(try guest(name, "systemctl is-enabled sleep.target || true", in: environment) == "masked")
            // Screenshots are in the guest's pixels: the template's display at scale 2.
            let shot = try screenshot(of: name, in: environment)
            #expect(shot.width == 2880 && shot.height == 1800, "\(shot.width) x \(shot.height)")
            #expect(Self.edgesDrawn(shot), "Hyprland fills the display")
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try environment.info(of: name).clipboard?.channel == .ready(user: Self.account)
                }, "\(String(describing: try? environment.info(of: name).clipboard))")
            try await checkTheHyprlandBoxes(of: name, in: environment)

            let mark = try environment.lastEvent(of: name)
            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.info(of: name).status.state == .stopped
                })
            #expect(
                try environment.event(
                    "stopping: Asking the guest agent to shut the guest down.", of: name, after: mark) != nil)
            #expect(try environment.event("stopping: Pressing the power button.", of: name, after: mark) == nil)
        }

        // MARK: - GNOME and KDE Plasma on Wayland

        enum WaylandRow: String, CaseIterable, Sendable {
            case gnome, kde

            // GNOME is the catalog's Ubuntu desktop, set up in its creation; KDE Plasma's fixture installs it at the
            // first start, with 3D on as the catalog's desktops have it.
            var arguments: [String] {
                switch self {
                case .gnome: ["--image", MachineTemplate.ubuntuDesktopID]
                case .kde:
                    [
                        "--image", "fedora-44", "--memory", "6G", "--3d", "--user-data",
                        LinuxDesktop.fixtures.appending(path: "desktop-kde.yaml").path,
                    ]
                }
            }

            var password: String? { self == .gnome ? LinuxDesktop.password : nil }

            // Run one desktop at a time with OSMATES_LINUX_DESKTOP_ROWS=gnome or kde to limit VM resource use.
            static var selected: [WaylandRow] {
                let named = ProcessInfo.processInfo.environment["OSMATES_LINUX_DESKTOP_ROWS"]?.split(separator: ",")
                return named.map { names in allCases.filter { names.contains(Substring($0.rawValue)) } } ?? allCases
            }
        }

        // Ubuntu's desktop as its set-up leaves it: GDM's sign-in, no first-login set-up, GNOME never locking or sleeping
        // by itself, 3D through virgl, and NetworkManager alone on the network (ADR-0234).
        func checkUbuntusDesktop(_ name: String, in environment: IntegrationEnvironment) throws {
            #expect(try guest(name, "systemctl get-default", in: environment) == "graphical.target")
            #expect(try guest(name, "systemctl is-enabled sleep.target || true", in: environment) == "masked")
            #expect(
                try guest(name, "[ -e /usr/libexec/gnome-initial-setup ] && echo present || echo none", in: environment)
                    == "none")
            let settings =
                "dconf read /org/gnome/desktop/screensaver/lock-enabled; dconf read /org/gnome/desktop/session/idle-delay"
            #expect(try guest(name, settings, in: environment) == "false\nuint32 0")
            #expect(
                try guest(name, "grep -x 'AutomaticLogin=\(Self.account)' /etc/gdm3/custom.conf", in: environment)
                    == "AutomaticLogin=\(Self.account)")
            let features = try guest(name, "dmesg | grep -F '[drm] features'", in: environment)
            #expect(features.contains("+virgl"), "\(features)")
            let network = try guest(name, "nmcli -t -f TYPE,STATE device", in: environment)
            #expect(network.contains("ethernet:connected"), "\(network)")
            #expect(try guest(name, "systemctl is-active systemd-networkd || true", in: environment) == "inactive")
        }

        // What a desktop row without its session did, read while the machine runs: a stop ends the worker's log, and the
        // set-up's own log is on the guest's disk alone, which ssh reads without an agent.
        private func keepTheSetUp(of name: String, since started: Date, in environment: IntegrationEnvironment) {
            let worker = (try? environment.workerLog(of: name, since: started).joined(separator: "\n")) ?? ""
            Attachment.record(worker.isEmpty ? "no worker log" : worker, named: "\(name)-worker.txt")
            let console =
                (try? environment.run(
                    environment.cli, "vm", "logs", name, "--source", "console", "--bytes",
                    "\(VirtualMachineSupervisor.maximumLog)")) ?? "the console was not read"
            Attachment.record(console, named: "\(name)-console.txt")
            let setUp =
                (try? IntegrationEnvironment.finished(
                    environment.cli,
                    [
                        "ssh", name, "--", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "-n",
                        "sudo -n sh -c 'cloud-init status --long; tail -c 65536 /var/log/cloud-init-output.log'",
                    ], timeout: .seconds(180))).map {
                    $0.worked ? $0.output : "ssh did not read it: \($0.output)\($0.errors)"
                }
                ?? "ssh did not run"
            Attachment.record(setUp, named: "\(name)-cloud-init-output.txt")
        }

        // Compare the time to a session, the display manager, the session's type and user, first-login windows,
        // lock or blank after 10 idle minutes, the dialog, the resize and the power key's stop.
        @Test(.timeLimit(.minutes(80)), arguments: WaylandRow.selected)
        func wayland(_ row: WaylandRow) async throws {
            let environment = try #require(environment)
            let name = "desktop-\(row.rawValue)-\(UUID().uuidString.prefix(6).lowercased())"
            defer { release(name, row: row.rawValue, in: environment) }
            let created = try await create(
                row.arguments + ["--user", Self.account, "--display", "1280x800"]
                    + IntegrationEnvironment.linuxDesktopEngineArguments, name: name,
                password: row.password, timeout: .seconds(2700), in: environment)
            print(
                "Linux desktop \(row.rawValue) creation: \(created.seconds) s, steps \(created.steps.map(\.description))"
            )
            if row == .gnome {
                #expect(created.machine.source?.image == MachineTemplate.ubuntuDesktopID)
                #expect(created.setUpWorkerFound && created.windows == 0, "the set-up's worker, with no window")
                #expect(created.steps.contains(.installingDesktop(fraction: 1)), "\(created.steps)")
            }
            let started = ContinuousClock.now
            let startedAt = Date.now
            // KDE's fixture installs the desktop before cloud-final installs the agent, then reboots.
            try environment.run(environment.cli, "vm", "start", name, "--no-window")
            let signedIn = try await environment.eventually(timeout: .seconds(2400), every: .seconds(10)) {
                try environment.info(of: name).agent?.session?.user == Self.account
            }
            print(
                "Linux desktop \(row.rawValue) start to a session: \((ContinuousClock.now - started).components.seconds) s"
            )
            if !signedIn {
                keepTheSetUp(of: name, since: startedAt, in: environment)
            }
            #expect(signedIn, "\(row.rawValue): the account's session")
            guard signedIn else { return }
            let manager = try guest(
                name, "systemctl status display-manager.service --no-pager | head -3", in: environment)
            print("Linux desktop \(row.rawValue) display manager: \(manager)")
            let seat = try guest(
                name,
                "\(Self.activeSession) -p Type -p Name; id -u \(Self.account)",
                in: environment)
            #expect(seat.contains("Type=wayland") && seat.contains("Name=\(Self.account)"), "\(seat)")
            print("Linux desktop \(row.rawValue) session: \(seat)")
            print("Linux desktop \(row.rawValue) first screen: \(try environment.screenText(of: name))")
            #expect(try desktop(name, "echo $WAYLAND_DISPLAY", in: environment).isEmpty == false)
            try await checkTheOutputs(of: name, scale: created.machine.display?.scale, in: environment)
            if row == .gnome {
                try checkUbuntusDesktop(name, in: environment)
            }

            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }
            let keysWithoutAClick = try await checkTheDialog(
                on: name, typingFirst: true, session: session, in: environment)
            print(
                "Linux desktop \(row.rawValue) the dialog takes keys without a click: "
                    + "\(keysWithoutAClick.map { "\($0)" } ?? "the dialog did not show")")
            try await checkTheWaylandTree(row, of: name, in: environment)

            try environment.run(environment.cli, "vm", "resize", name, "1600x900")
            for (wait, sleep) in [(2, 2), (5, 3)] {
                try await Task.sleep(for: .seconds(sleep))
                let shot = try screenshot(of: name, in: environment)
                print(
                    "Linux desktop \(row.rawValue) \(wait) s after 1600x900: \(shot.width)x\(shot.height), edges drawn "
                        + "\(Self.edgesDrawn(shot))")
            }
            let mode =
                row == .kde
                ? try? desktop(name, "kscreen-doctor -o", in: environment)
                : try? desktop(
                    name,
                    "gdbus call --session --dest org.gnome.Mutter.DisplayConfig --object-path "
                        + "/org/gnome/Mutter/DisplayConfig --method org.gnome.Mutter.DisplayConfig.GetCurrentState",
                    in: environment)
            print("Linux desktop \(row.rawValue) mode: \(mode ?? "unread")")
            let follows = Self.edgesDrawn(try screenshot(of: name, in: environment))
            withKnownIssue("\(row.rawValue) keeps its mode after a resize: \(mode ?? "unread")", isIntermittent: true) {
                #expect(follows)
            }
            // The tree's display is the output the desktop shows, the screenshot's size whatever mode the guest kept.
            if let resized = try? environment.elements(of: name, ["--scope", "screen"]).tree {
                let shot = try screenshot(of: name, in: environment)
                let sizes = "\(resized.displayWidth)x\(resized.displayHeight), \(shot.width)x\(shot.height) shown"
                #expect(
                    resized.displayWidth == shot.width && resized.displayHeight == shot.height,
                    "\(row.rawValue): \(sizes)")
            } else {
                Issue.record("Desktop accessibility \(row.rawValue): a screen read after the resize")
            }

            try await Task.sleep(for: .seconds(600))
            print("Linux desktop \(row.rawValue) after 10 idle minutes: \(try environment.screenText(of: name))")
            let stopped = ContinuousClock.now
            try environment.run(environment.cli, "vm", "stop", name, timeout: .seconds(180))
            print("Linux desktop \(row.rawValue) vm stop: \((ContinuousClock.now - stopped).components.seconds) s")
        }
    }
}
