import Foundation
import OSMatesDomain
import Testing

// Linux machines from vendors' arm64 disk images by URL, file and ASIF, with the person's user-data, one guest at a time
// (ADR-0090). The first run downloads about 6.8 GB into the image cache, which keeps it.
extension IntegrationTests {
    @Suite(.serialized) struct CustomImages {
        let environment = IntegrationEnvironment.current
        static let library = URL.applicationSupportDirectory.appending(
            path: "OSMates/Machines", directoryHint: .isDirectory)
        static let cache = URL.cachesDirectory.appending(path: "OSMates/Images", directoryHint: .isDirectory)

        enum Source: Sendable, CustomStringConvertible {
            case url(String, checksum: String)
            // Downloaded by the test into its folder, then handed over by path.
            case downloadedFile(String)
            // An ASIF image `diskutil` makes from the Debian RAW the cache holds.
            case asifOfDebian

            var description: String {
                switch self {
                case .url(let url, _), .downloadedFile(let url): URL(string: url)?.lastPathComponent ?? url
                case .asifOfDebian: "ASIF"
                }
            }
        }

        enum UserData: Sendable {
            case cloudConfig, script, mime, gzippedMIME, jinja
        }

        struct Image: Sendable, CustomStringConvertible {
            var name: String
            var source: Source
            var userData: UserData
            var openRC = false
            // Alpine's Limine has no tool for its command line, so its kernel keeps the image's console (ADR-0073).
            var logsTheKernel = true

            var description: String { name }
        }

        static let debianFolder = "https://cloud.debian.org/images/cloud/trixie/latest"
        static let fedoraFolder = "https://dl.fedoraproject.org/pub/fedora/linux/releases/44/Cloud/aarch64/images"
        static let alpineFolder = "https://dl-cdn.alpinelinux.org/alpine/v3.24/releases/cloud"
        static let suseFolder = "https://download.opensuse.org/distribution/leap/16.0/appliances"
        static let tumbleweedFolder = "https://download.opensuse.org/ports/aarch64/tumbleweed/appliances"

        static let images: [Image] = [
            Image(
                name: "debian",
                source: .url(
                    "\(debianFolder)/debian-13-genericcloud-arm64.raw", checksum: "\(debianFolder)/SHA512SUMS"),
                userData: .cloudConfig),
            Image(
                name: "ubuntu",
                source: .downloadedFile(
                    "https://cloud-images.ubuntu.com/releases/26.04/release/ubuntu-26.04-server-cloudimg-arm64.img"),
                userData: .script),
            Image(
                name: "fedora",
                source: .url(
                    "\(fedoraFolder)/Fedora-Cloud-Base-Generic-44-1.7.aarch64.qcow2",
                    checksum: "\(fedoraFolder)/Fedora-Cloud-44-1.7-aarch64-CHECKSUM"),
                userData: .mime),
            Image(
                name: "alpine",
                source: .url(
                    "\(alpineFolder)/alpine-3.24.3-aarch64-cloudinit-r0.qcow2",
                    checksum: "\(alpineFolder)/alpine-3.24.3-aarch64-cloudinit-r0.qcow2.sha512"),
                userData: .gzippedMIME, openRC: true, logsTheKernel: false),
            Image(
                name: "suse",
                source: .url(
                    "\(suseFolder)/Leap-16.0-Minimal-VM.aarch64-Cloud.qcow2",
                    checksum: "\(suseFolder)/Leap-16.0-Minimal-VM.aarch64-Cloud.qcow2.sha256"),
                userData: .jinja),
            Image(
                name: "tumbleweed",
                source: .url(
                    "\(tumbleweedFolder)/openSUSE-Tumbleweed-Minimal-VM.aarch64-Cloud.qcow2",
                    checksum: "\(tumbleweedFolder)/openSUSE-Tumbleweed-Minimal-VM.aarch64-Cloud.qcow2.sha256"),
                userData: .cloudConfig),
            Image(name: "asif", source: .asifOfDebian, userData: .cloudConfig),
        ]

        static var decoder: JSONDecoder {
            PublishedJSON.decoder()
        }

        // The person's part: a second user, a file, a line appended at the first boot only, and a host name, in the
        // form `kind` gives. Fedora's cloud-init prefers the FQDN over `hostname` (ADR-0090 point 10).
        static func userData(_ kind: UserData, in folder: URL) throws -> URL {
            let config = """
                #cloud-config
                hostname: person-host
                prefer_fqdn_over_hostname: false
                users:
                  - default
                  - name: person
                    shell: /bin/sh
                write_files:
                  - path: /etc/osmates-test/person.txt
                    content: "from the person\\n"
                runcmd:
                  - [sh, -c, "echo ran >> /var/tmp/osmates-marker"]

                """
            let script = """
                #!/bin/sh
                mkdir -p /etc/osmates-test
                echo "from the person" > /etc/osmates-test/person.txt
                echo ran >> /var/tmp/osmates-marker
                hostnamectl set-hostname person-host || hostname person-host

                """
            let mime = """
                MIME-Version: 1.0
                Content-Type: multipart/mixed; boundary="person"

                --person
                Content-Type: text/cloud-config

                #cloud-config
                hostname: person-host
                prefer_fqdn_over_hostname: false
                users:
                  - default
                  - name: person
                    shell: /bin/sh
                write_files:
                  - path: /etc/osmates-test/person.txt
                    content: "from the person\\n"
                --person
                Content-Type: text/x-shellscript

                #!/bin/sh
                echo ran >> /var/tmp/osmates-marker
                --person--

                """
            let file = folder.appending(path: "user-data-\(UUID().uuidString)")
            switch kind {
            case .cloudConfig:
                try Data(config.utf8).write(to: file)
            case .script:
                try Data(script.utf8).write(to: file)
            case .mime:
                try Data(mime.utf8).write(to: file)
            case .gzippedMIME:
                try Data(mime.utf8).write(to: file)
                try IntegrationEnvironment.run(URL(filePath: "/usr/bin/gzip"), ["-n", file.path])
                return file.appendingPathExtension("gz")
            case .jinja:
                try Data(
                    ("## template: jinja\n"
                        + config.replacingOccurrences(of: "person-host", with: "{{ 'person' }}-host")).utf8
                )
                .write(to: file)
            }
            return file
        }

        // The arguments of `vm create` that name the image.
        func imageArguments(_ source: Source, in environment: IntegrationEnvironment) throws -> [String] {
            switch source {
            case .url(let url, let checksum):
                return ["--image", url, "--checksum", checksum]
            case .downloadedFile(let url):
                let file = environment.workDirectory.appending(path: URL(string: url)?.lastPathComponent ?? "image")
                if !FileManager.default.fileExists(atPath: file.path) {
                    try environment.run(
                        URL(filePath: "/usr/bin/curl"), "--fail", "--location", "--silent", "--output", file.path, url,
                        timeout: .seconds(1800))
                }
                return ["--image", file.path]
            case .asifOfDebian:
                let raw = try debianRAW()
                let asif = environment.workDirectory.appending(path: "debian.asif")
                if !FileManager.default.fileExists(atPath: asif.path) {
                    try environment.run(
                        URL(filePath: "/usr/sbin/diskutil"), "image", "create", "from", "--format", "ASIF", raw.path,
                        asif.path, timeout: .seconds(1200))
                }
                return ["--image", asif.path]
            }
        }

        // The Debian RAW the first image put in the cache.
        func debianRAW() throws -> URL {
            let entries = try FileManager.default.contentsOfDirectory(at: Self.cache, includingPropertiesForKeys: nil)
            let entry = try #require(
                entries.first { entry in
                    let record = (try? String(contentsOf: entry.appending(path: "image.json"), encoding: .utf8)) ?? ""
                    return record.contains("debian-13-genericcloud-arm64.raw")
                }, "the Debian RAW is created first")
            return entry.appending(path: "disk.img")
        }

        func create(
            _ name: String, _ arguments: [String], userData: URL?, key: URL, in environment: IntegrationEnvironment
        )
            throws -> (MachineDetails, Duration)
        {
            var command: [String] = ["vm", "create", name]
            command += arguments
            if let userData {
                command += ["--user-data", userData.path]
            }
            command += ["--memory", "2G", "--disk", "8G", "--user", "osmates"]
            command += ["--ssh-key", key.appendingPathExtension("pub").path, "--json"]
            let started = ContinuousClock.now
            let output = try IntegrationEnvironment.run(environment.cli, command, timeout: .seconds(3600))
            let machine = try Self.decoder.decode(MachineDetails.self, from: Data(output.utf8))
            return (machine, ContinuousClock.now - started)
        }

        @Test(.timeLimit(.minutes(90)), arguments: images)
        func createsAMachineFromEachImage(_ image: Image) async throws {
            let environment = try #require(environment)
            let name = "it-\(image.name)-\(UUID().uuidString.prefix(8).lowercased())"
            let key = try environment.makeSSHKey(named: name)
            let userData = try Self.userData(image.userData, in: environment.workDirectory)
            let arguments = try imageArguments(image.source, in: environment)
            let (machine, took) = try create(name, arguments, userData: userData, key: key, in: environment)
            defer { environment.remove(name) }
            print("\(image.name): created in \(took)")
            #expect(machine.source?.image == "linux" && machine.diskSize == 8 << 30)
            #expect(machine.source?.location?.contains("?") == false)

            let started = ContinuousClock.now
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            print("\(image.name): agent answered \(ContinuousClock.now - started) after the start")
            try checkAccount(name, image: image, in: environment)
            try checkPersonsUserData(name, kind: image.userData, in: environment)
            try await checkAgentRestarts(name, image: image, in: environment)
            let info = try environment.info(of: name)
            #expect(info.configuration?.source?.location == machine.source?.location)
            #expect(!info.agentNeverAnswered)
            let root = try environment.guestOutput(name, "/bin/sh", "-c", "df -k / | tail -1 | awk '{print $2}'")
            print("\(image.name): / is \(root) KiB")
            #expect((UInt64(root) ?? 0) * 1024 > 4 << 30, "/ grew with the 8 GiB disk")

            try cut(name, in: environment)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            #expect(
                try environment.guestOutput(name, "cat", "/var/tmp/osmates-marker") == "ran",
                "the person's part ran once")
            let bundle = MachineBundle(library: Self.library, id: machine.id)
            if image.logsTheKernel {
                try await CloudImages.checkKernelConsole(of: name, in: bundle, environment)
            }
            try cut(name, in: environment)

            if image.name == "debian" {
                try checkCloneRunsNoUserData(of: name, in: environment)
            }
            // A second machine from the same source is a clone of the cache's disk.
            let second = "\(name)-2"
            let (_, again) = try create(second, arguments, userData: nil, key: key, in: environment)
            environment.remove(second)
            print("\(image.name): second creation in \(again)")
            #expect(again < .seconds(5), "\(again)")
            if image.logsTheKernel {
                try await CloudImages.checkKernelPanic(of: name, in: machine.spec(in: bundle), environment)
            }
        }

        // The account has a shell that exists, takes the SSH key and is an administrator, through sudo or doas.
        func checkAccount(_ name: String, image: Image, in environment: IntegrationEnvironment) throws {
            let shell = try environment.guestOutput(name, "/bin/sh", "-c", "getent passwd osmates | cut -d: -f7")
            #expect(try environment.guestOutput(name, "/bin/sh", "-c", "test -x '\(shell)' && echo ok") == "ok")
            #expect(try environment.osmatesSSHDirectly(name, "id -un") == "osmates")
            let admin = image.openRC ? "doas -n true && echo ok" : "sudo -n true && echo ok"
            #expect(try environment.osmatesSSHDirectly(name, admin) == "ok")
            let active =
                image.openRC
                ? try environment.guestOutput(
                    name, "/bin/sh", "-c", "rc-service osmates-agent status | grep -c started")
                : try environment.guestOutput(name, "systemctl", "is-active", "osmates-agent")
            #expect(active == (image.openRC ? "1" : "active"))
        }

        // The person's marker, file and host name, and both accounts, which cloud-init merged into one cloud-config.
        func checkPersonsUserData(_ name: String, kind: UserData, in environment: IntegrationEnvironment) throws {
            #expect(try environment.guestOutput(name, "cat", "/var/tmp/osmates-marker") == "ran")
            #expect(try environment.guestOutput(name, "cat", "/etc/osmates-test/person.txt") == "from the person")
            #expect(try environment.guestOutput(name, "hostname") == "person-host", "the person's value wins")
            #expect(try environment.guestOutput(name, "id", "-un", "osmates") == "osmates")
            guard kind != .script else { return }
            #expect(try environment.guestOutput(name, "id", "-un", "person") == "person")
            let config = try environment.guestOutput(name, "cat", "/var/lib/cloud/instance/cloud-config.txt")
            #expect(config.contains("name: osmates") && config.contains("name: person"), "\(config)")
        }

        // A power cut right after a write can lose it: ext4 allocates the write's blocks only when it writes them back.
        func cut(_ name: String, in environment: IntegrationEnvironment) throws {
            _ = try environment.guestOutput(name, "sync")
            try environment.run(environment.cli, "vm", "stop", name, "--force")
        }

        // supervise-daemon or systemd starts the agent again within 10 s of a kill, as another process. The kill runs
        // in its own session, since the release of `vm exec`'s program kills its process group (ADR-0032).
        func checkAgentRestarts(_ name: String, image: Image, in environment: IntegrationEnvironment) async throws {
            let find = "pidof osmates-agent || pgrep -x osmates-agent"
            let killed = try environment.guestOutput(name, "/bin/sh", "-c", find)
            try #require(!killed.isEmpty && killed.allSatisfy { $0.isNumber || $0 == " " }, "the agent's process")
            _ = try environment.exec(
                name, ["/bin/sh", "-c", "setsid sh -c 'sleep 1; kill -9 \(killed)' > /dev/null 2>&1 < /dev/null &"])
            try await Task.sleep(for: .seconds(2))
            let started = ContinuousClock.now
            var running = ""
            #expect(
                try await environment.eventually(timeout: .seconds(10), every: .milliseconds(500)) {
                    running = try environment.guestOutput(name, "/bin/sh", "-c", find)
                    return !running.isEmpty && running != killed
                }, "the agent's process was \(killed), now \(running)")
            print("\(image.name): the agent answered again \(ContinuousClock.now - started) after the kill")
        }

        // A clone is a new instance, whose seed holds OSMates' part only.
        func checkCloneRunsNoUserData(of name: String, in environment: IntegrationEnvironment) throws {
            let clone = "\(name)-clone"
            try environment.run(environment.cli, "vm", "clone", name, clone)
            defer { environment.remove(clone) }
            try environment.run(environment.cli, "vm", "start", clone, "--wait", "agent")
            #expect(try environment.guestOutput(clone, "cat", "/var/tmp/osmates-marker") == "ran")
            let instance = try environment.guestOutput(clone, "cat", "/var/lib/cloud/instance/user-data.txt")
            #expect(!instance.contains("osmates-marker"), "no person's part in the clone's seed")
            try cut(clone, in: environment)
        }

        // Each refused with the reason before a machine exists.
        @Test(.timeLimit(.minutes(60)))
        func refusesImagesThatDoNotBoot() throws {
            let environment = try #require(environment)
            let fixtures = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "OSMatesImagesTests/Fixtures")
            let cases: [(arguments: [String], reason: String)] = [
                (
                    [
                        "--image", "\(Self.debianFolder)/debian-13-genericcloud-amd64.qcow2", "--checksum",
                        "\(Self.debianFolder)/SHA512SUMS",
                    ], "BOOTX64.EFI"
                ),
                (
                    [
                        "--image", "\(Self.alpineFolder)/alpine-3.24.3-aarch64-cloudinit-r0.vhd", "--checksum",
                        "\(Self.alpineFolder)/alpine-3.24.3-aarch64-cloudinit-r0.vhd.sha512",
                    ], "VHD"
                ),
                (["--image", fixtures.appending(path: "with-backing-file.qcow2").path], "backing file"),
                (
                    ["--image", "http://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-arm64.raw"],
                    "https"
                ),
                (["--image", "\(Self.debianFolder)/debian-13-genericcloud-arm64.raw"], "SHA512SUMS"),
                (
                    [
                        "--image", "\(Self.alpineFolder)/alpine-3.24.3-aarch64-cloudinit-r0.qcow2", "--checksum",
                        "sha512:" + String(repeating: "0", count: 128),
                    ], "does not match"
                ),
            ]
            for (index, refused) in cases.enumerated() {
                let name = "it-refused-\(index)-\(UUID().uuidString.prefix(6).lowercased())"
                defer { environment.remove(name) }
                let started = ContinuousClock.now
                let failure = environment.failure(["vm", "create", name] + refused.arguments)
                // With the download, for the PR's record of how soon each refusal comes.
                print("refused \(refused.reason) in \(ContinuousClock.now - started)")
                #expect(failure?.contains(refused.reason) == true, "\(refused.arguments): \(failure ?? "created")")
                #expect(
                    !FileManager.default.fileExists(
                        atPath: Self.library.appending(path: "\(name).\(MachineBundle.pathExtension)").path))
                #expect((try? environment.info(of: name).configuration) == nil)
            }
        }

        // An image without cloud-init boots; the hint's command, typed at its console, installs the agent.
        @Test(.timeLimit(.minutes(60)))
        func runsAnImageWithoutCloudInit() async throws {
            let environment = try #require(environment)
            let name = "it-nocloud-\(UUID().uuidString.prefix(8).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--image", "\(Self.debianFolder)/debian-13-nocloud-arm64.qcow2",
                "--checksum", "\(Self.debianFolder)/SHA512SUMS", "--display", "1280x800", timeout: .seconds(3600))
            defer { environment.remove(name) }
            #expect(try !environment.info(of: name).agentNeverAnswered)
            let failure = environment.failure(["vm", "start", name, "--wait", "agent"])
            #expect(failure?.contains(CloudInitSeed.manualInstallCommand) == true, "\(failure ?? "it answered")")
            #expect(try environment.info(of: name).agentNeverAnswered)
            let wizard = try await passFirstBootWizard(of: name, in: environment)
            try #require(
                wizard.atLogin, "no login prompt: \((try? environment.screenText(of: name)) ?? "no screen text")")
            try environment.run(environment.cli, "vm", "type", name, "root")
            try environment.run(environment.cli, "vm", "key", name, "return")
            if wizard.rootPassword {
                try #require(
                    try await environment.eventually(timeout: .seconds(30), every: .seconds(2)) {
                        try asksForThePassword(name, in: environment)
                    }, "no password prompt: \((try? environment.screenText(of: name)) ?? "no screen text")")
                try environment.run(environment.cli, "vm", "type", name, Self.rootPassword)
                try environment.run(environment.cli, "vm", "key", name, "return")
            }
            try await Task.sleep(for: .seconds(3))
            try environment.run(environment.cli, "vm", "type", name, CloudInitSeed.manualInstallCommand)
            try environment.run(environment.cli, "vm", "key", name, "return")
            #expect(
                try await environment.eventually(timeout: .seconds(60), every: .seconds(2)) {
                    try environment.guestOutput(name, "true") == ""
                })
            #expect(try !environment.info(of: name).agentNeverAnswered)
        }

        static let rootPassword = "Nocloud-Root-7429"

        // A line below the last login line that starts with "Pass" and has a colon: Vision reads the console's
        // "Password:" as "Passuord:" too.
        func asksForThePassword(_ name: String, in environment: IntegrationEnvironment) throws -> Bool {
            let lines = try environment.screenLines(of: name)
            guard let login = lines.filter({ $0.text.contains("login:") }).map(\.y).max() else { return false }
            return lines.contains { line in
                let text = line.text.trimmingCharacters(in: .whitespaces).lowercased()
                return line.y > login && text.hasPrefix("pass") && text.contains(":")
            }
        }

        // Return skips a question, but an empty root password locks root, so root gets one at that question and its
        // confirmation. An answered question stays on screen, hence the 15 s.
        func passFirstBootWizard(of name: String, in environment: IntegrationEnvironment) async throws
            -> (atLogin: Bool, rootPassword: Bool)
        {
            let deadline = ContinuousClock.now + .seconds(180)
            var presses = 0
            var rootPassword = false
            var answered: (line: ScreenText, at: ContinuousClock.Instant)?
            while ContinuousClock.now < deadline {
                let lines = (try? environment.screenLines(of: name)) ?? []
                let latest = lines.sorted { $0.y < $1.y }.last { line in
                    ["login:", "Press any key", "empty to skip", "root password again"].contains {
                        line.text.contains($0)
                    }
                }
                if let latest {
                    if latest.text.contains("login:") { return (true, rootPassword) }
                    let question = { (text: String) in text.prefix { $0 != ":" } }
                    let isNew =
                        answered.map { question($0.line.text) != question(latest.text) || $0.line.y != latest.y }
                        ?? true
                    let isMissed = answered.map { ContinuousClock.now - $0.at > .seconds(15) } ?? false
                    if presses < 10, isNew || isMissed {
                        presses += 1
                        answered = (latest, ContinuousClock.now)
                        if latest.text.contains("root password") {
                            rootPassword = true
                            print("nocloud: the root password at \"\(latest.text)\"")
                            try environment.run(environment.cli, "vm", "type", name, Self.rootPassword)
                        } else {
                            print("nocloud: Return at \"\(latest.text)\"")
                        }
                        try environment.run(environment.cli, "vm", "key", name, "return")
                    }
                }
                try await Task.sleep(for: .seconds(2))
            }
            return (false, rootPassword)
        }

        // An agent's session makes a machine from a URL with its checksum and user-data; one without the checksum
        // learns of the file beside the image.
        @Test(.timeLimit(.minutes(60)))
        func createsFromAURLThroughMCP() async throws {
            let environment = try #require(environment)
            try environment.allowAgentsToMakeMachines()
            let name = "it-mcp-\(UUID().uuidString.prefix(8).lowercased())"
            let session = try MCPSession(environment: environment, machine: name, allowing: false)
            defer {
                session.close()
                environment.remove(name)
            }
            let image = "\(Self.suseFolder)/Leap-16.0-Minimal-VM.aarch64-Cloud.qcow2"
            let created = try session.call(
                "vm_create",
                [
                    "name": name, "image": image, "checksum": "\(image).sha256",
                    "user_data": "#cloud-config\nruncmd:\n  - [sh, -c, \"echo mcp > /var/tmp/osmates-marker\"]\n",
                    "memory_gib": 2, "disk_gib": 8, "wait_seconds": 30,
                ])
            var text = MCPSession.text(of: created)
            if let job = (created["structuredContent"] as? [String: Any])?["job"] as? String {
                for _ in 0..<120 where text.contains("is still running") {
                    text = MCPSession.text(of: try session.call("job_status", ["job": job, "wait_seconds": 30]))
                }
            }
            #expect(text.contains(name), "\(text)")
            _ = try session.call("vm_start", ["name": name, "wait_for": "agent", "wait_seconds": 30])
            let marker = try session.call("vm_exec", ["vm": name, "argv": ["cat", "/var/tmp/osmates-marker"]])
            #expect(MCPSession.text(of: marker).contains("mcp"))
            let refused = try session.call(
                "vm_create", ["name": "\(name)-2", "image": image, "wait_seconds": 30])
            #expect(MCPSession.text(of: refused).contains("\(image).sha256"), "\(MCPSession.text(of: refused))")
            environment.remove("\(name)-2")
        }
    }
}
