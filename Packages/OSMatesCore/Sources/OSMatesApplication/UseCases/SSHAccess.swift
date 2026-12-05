import Foundation
import OSMatesDomain

// What the guest agent does for the person's ssh: authorizes the machine's key for an account, and reads sshd's host
// keys, which only the host checks (ADR-0056).
public struct SSHAccess: Sendable {
    public struct Timing: Sendable {
        // How long a Linux guest gets to make its host keys, which cloud-init does at its first boot, and how often it
        // is asked meanwhile.
        public var hostKeyWait: Duration
        public var poll: Duration

        public init(hostKeyWait: Duration = .seconds(60), poll: Duration = .seconds(1)) {
            self.hostKeyWait = hostKeyWait
            self.poll = poll
        }
    }

    public typealias Guest = @Sendable (GuestRequest) async throws -> GuestReply
    // A command the caller starts and follows to its end (ADR-0071).
    public typealias Run = @Sendable (GuestCommand) async throws -> GuestCommandResult

    private let machine: String
    private let system: GuestOperatingSystem
    private let timing: Timing
    private let guest: Guest
    private let runCommand: Run

    public init(
        machine: String, system: GuestOperatingSystem, timing: Timing = Timing(), guest: @escaping Guest,
        run: @escaping Run
    ) {
        self.machine = machine
        self.system = system
        self.timing = timing
        self.guest = guest
        runCommand = run
    }

    static let commandTimeout = Duration.seconds(30)

    // Run as the account, with the key's line on standard input; prints the account's home. A line with the key
    // already counts whatever its comment, which names the host name the machine had then (ADR-0235).
    static let unixScript = """
        umask 077
        mkdir -p "$HOME/.ssh" || exit 1
        f="$HOME/.ssh/authorized_keys"
        IFS= read -r key || exit 1
        touch "$f" || exit 1
        set -f; set -- $key; set +f
        if ! grep -qF -- "$1 $2" "$f"; then
          if [ -s "$f" ] && [ -n "$(tail -c 1 "$f")" ]; then printf '\\n' >> "$f" || exit 1; fi
          printf '%s\\n' "$key" >> "$f" || exit 1
        fi
        printf '%s' "$HOME"
        """

    // Run as LocalSystem, with the key's line on standard input. The key opens administrators' accounts, from the
    // file Microsoft names, which only Administrators and SYSTEM may access, by security identifier.
    static let windowsScript = """
        $ErrorActionPreference = 'Stop'
        $service = Get-Service -Name sshd -ErrorAction SilentlyContinue
        if ($null -eq $service) { exit 3 }
        if ($service.Status -ne 'Running') { exit 4 }
        $key = [Console]::In.ReadLine()
        $fields = $key.Split(' ')
        $blob = $fields[0] + ' ' + $fields[1]
        $file = Join-Path $env:ProgramData 'ssh\\administrators_authorized_keys'
        $lines = @()
        if (Test-Path -LiteralPath $file) {
          $lines = @(Get-Content -LiteralPath $file)
          $bytes = [IO.File]::ReadAllBytes($file)
          if ($bytes.Length -gt 0 -and $bytes[-1] -ne 10) { Add-Content -LiteralPath $file -Value '' }
        }
        if (-not ($lines | Where-Object { $_.Contains($blob) })) { Add-Content -LiteralPath $file -Value $key }
        & icacls.exe $file /inheritance:r /grant '*S-1-5-32-544:F' /grant '*S-1-5-18:F' | Out-Null
        if ($LASTEXITCODE -ne 0) { exit 5 }
        """

    // The machine's key for the account ssh logs in as, added where it is missing; returns the account's home.
    public func authorize(_ line: String, as user: String) async throws -> String {
        switch system {
        case .linux, .macOS, .freeBSD: return try await authorizeOnUnix(line, as: user)
        case .windows: return try await authorizeOnWindows(line, as: user)
        }
    }

    private func authorizeOnUnix(_ line: String, as user: String) async throws -> String {
        let result: GuestCommandResult
        do {
            result = try await run(["/bin/sh", "-c", Self.unixScript], as: user, input: line + "\n")
        } catch ServiceError.guestRequestFailed(let reason) where reason.contains("there is no user") {
            throw ServiceError.sshUnavailable("No account \(user) in \(machine).")
        }
        guard result.exitCode == 0 else {
            throw failure("could not add OSMates' key to \(user)'s authorized_keys", result)
        }
        let home = Self.home(String(decoding: result.standardOutput, as: UTF8.self), user: user, system: system)
        if system == .linux {
            try await restoreLabels(of: home + "/.ssh")
        }
        return home
    }

    // SELinux ignores a key whose file lacks ssh_home_t, which a folder the agent made may.
    private func restoreLabels(of folder: String) async throws {
        let restorecon = "/usr/sbin/restorecon"
        do {
            _ = try await guest(.fileStatus(path: restorecon))
        } catch ServiceError.guestRequestFailed {
            return
        }
        let result = try await run([restorecon, "-R", folder])
        guard result.exitCode == 0 else { throw failure("could not label \(folder) for SELinux", result) }
    }

    private func authorizeOnWindows(_ line: String, as user: String) async throws -> String {
        let result = try await run(GuestCommand.powerShell(Self.windowsScript), input: line + "\n")
        switch result.exitCode {
        case 0: return Self.home("", user: user, system: .windows)
        case 3: throw ServiceError.sshUnavailable(Self.windowsServerMissing(machine))
        case 4: throw ServiceError.sshUnavailable(Self.windowsServerStopped(machine))
        default: throw failure("could not add OSMates' key to administrators_authorized_keys", result)
        }
    }

    static func windowsServerMissing(_ machine: String) -> String {
        "\(machine) has no OpenSSH Server, which OSMates does not install. Add it, and let its firewall rule cover "
            + "OSMates' network, with Microsoft's commands: \(WindowsOpenSSH.installLine(for: machine))."
    }

    static func windowsServerStopped(_ machine: String) -> String {
        "OpenSSH Server does not run in \(machine). Start it, and let its firewall rule cover OSMates' network: "
            + "\(WindowsOpenSSH.startLine(for: machine))."
    }

    // What the account's shell gave as its home, if it is an absolute path of printable characters, else where the
    // system puts homes. VS Code's Remote-SSH opens Windows paths as /C:/...
    static func home(_ printed: String, user: String, system: GuestOperatingSystem) -> String {
        if system != .windows, printed.hasPrefix("/"), printed.utf8.count < 1024,
            !printed.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        {
            return printed
        }
        return switch system {
        case .linux, .freeBSD: user == "root" ? "/root" : "/home/\(user)"
        case .macOS: "/Users/\(user)"
        case .windows: "/C:/Users/\(user)"
        }
    }

    // sshd's host keys that pass `SSHPublicKey`'s rules. A macOS guest without any gets them from `ssh-keygen -A`, as
    // its sshd would at its first start; a Linux guest has a minute to make them.
    public func hostKeys(toPin: Bool) async throws -> [SSHPublicKey] {
        if toPin, system == .linux {
            await settleCloudInit()
        }
        var keys = try await readHostKeys()
        if keys.isEmpty, system == .macOS {
            let result = try await run(["/usr/bin/ssh-keygen", "-A"])
            guard result.exitCode == 0 else { throw failure("could not make the guest's SSH host keys", result) }
            keys = try await readHostKeys()
        }
        if keys.isEmpty, system == .linux {
            let deadline = SuspendingClock.now + timing.hostKeyWait
            while keys.isEmpty, SuspendingClock.now < deadline {
                try await Task.sleep(for: timing.poll)
                keys = try await readHostKeys()
            }
        }
        guard !keys.isEmpty else { throw ServiceError.sshUnavailable(noHostKeys) }
        return keys
    }

    // A clone's agent may answer before cloud-init's ssh module, which runs again for the new instance, replaced the
    // host keys its disk carries. Without cloud-init, or after the wait, the keys are read as they are.
    private func settleCloudInit() async {
        _ = try? await run(["/usr/bin/cloud-init", "status", "--wait"], timeout: timing.hostKeyWait)
    }

    private var noHostKeys: String {
        switch system {
        case .linux:
            "\(machine) has no SSH host keys. Install openssh-server in the guest with its package manager."
        case .macOS:
            "\(machine) has no SSH host keys, and `ssh-keygen -A` made none."
        case .freeBSD:
            "\(machine) has no SSH host keys. Start sshd in the guest: service sshd onestart."
        case .windows:
            "OpenSSH Server in \(machine) has made no host keys yet; restart it: "
                + WindowsOpenSSH.restartLine(for: machine) + "."
        }
    }

    // A missing file is skipped, and so is one that is not a single key line.
    private func readHostKeys() async throws -> [SSHPublicKey] {
        var keys: [SSHPublicKey] = []
        for path in SSHHostKeys.paths(for: system) {
            let reply: GuestReply
            do {
                reply = try await guest(.readFile(path: path, offset: 0, length: SSHHostKeys.maximumFileSize))
            } catch ServiceError.guestRequestFailed {
                continue
            }
            guard case .fileChunk(let chunk) = reply, chunk.isEnd, let key = try? SSHPublicKey(chunk.data),
                !keys.contains(key)
            else { continue }
            keys.append(key)
        }
        return keys
    }

    private func run(
        _ arguments: [String], as user: String? = nil, input: String? = nil, timeout: Duration = Self.commandTimeout
    ) async throws -> GuestCommandResult {
        try await runCommand(
            GuestCommand(arguments, user: user, standardInput: input.map { Data($0.utf8) }, timeout: timeout))
    }

    private func failure(_ what: String, _ result: GuestCommandResult) -> ServiceError {
        let text =
            system == .windows
            ? PowerShellStandardError.text(of: result.standardError)
            : String(decoding: result.standardError, as: UTF8.self)
        let said = GuestText.printable(text).trimmingCharacters(in: .whitespaces)
        let status = result.timedOut ? "timed out" : "exited with \(result.exitCode.map(String.init) ?? "a signal")"
        return .sshUnavailable(
            "The guest agent \(what) in \(machine): the command \(status)\(said.isEmpty ? "." : ": \(said)")")
    }
}
