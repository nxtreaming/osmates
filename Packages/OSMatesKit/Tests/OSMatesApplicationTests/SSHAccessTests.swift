import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

// The guest agent authorizes the machine's key and reads sshd's host keys; the host checks what it reads (ADR-0056).
@Suite(.timeLimit(.minutes(1))) struct SSHAccessTests {
    static let line = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBmq osmates dev"
    static let timing = SSHAccess.Timing(hostKeyWait: .milliseconds(100), poll: .milliseconds(10))

    final class Guest: Sendable {
        let agent: FakeGuestAgent
        let control: FakeMachineControl
        // A request the test answers itself, before the agent, and what it does before a command runs.
        let intercept = Mutex<(@Sendable (GuestRequest, FakeGuestAgent) throws -> GuestReply?)?>(nil)
        // The paths of the files read, in order.
        let reads = Mutex<[String]>([])
        let interceptRun = Mutex<(@Sendable (GuestCommand, FakeGuestAgent) throws -> Void)?>(nil)

        init(stdout: String = "/home/me", stderr: String = "", exitCode: Int32 = 0) {
            agent = FakeGuestAgent { _ in
                GuestCommandResult(
                    exitCode: exitCode, standardOutput: Data(stdout.utf8), standardError: Data(stderr.utf8))
            }
            control = FakeMachineControl(guest: agent)
        }

        func access(_ system: GuestOperatingSystem, timing: SSHAccess.Timing = SSHAccessTests.timing) -> SSHAccess {
            SSHAccess(
                machine: "dev", system: system, timing: timing,
                guest: { request in
                    if case .readFile(let path, _, _) = request {
                        self.reads.withLock { $0.append(path) }
                    }
                    if let intercept = self.intercept.withLock({ $0 }), let reply = try intercept(request, self.agent) {
                        return reply
                    }
                    return try await self.control.guest(request)
                },
                run: { command in
                    try self.interceptRun.withLock({ $0 })?(command, self.agent)
                    return try await self.agent.run(command)
                })
        }
    }

    func hostKey(_ seed: UInt8) throws -> (line: String, key: SSHPublicKey) {
        let line = FakeSSHKeys.line(seed)
        return (line + "\n", try SSHPublicKey(line: line))
    }

    @Test func readsTheHostKeysThatAreKeys() async throws {
        let guest = Guest()
        let ed25519 = try hostKey(1)
        guest.agent[file: "/etc/ssh/ssh_host_ed25519_key.pub"] = Data(ed25519.line.utf8)
        guest.agent[file: "/etc/ssh/ssh_host_ecdsa_key.pub"] = Data("@revoked * ssh-ed25519 AAAA\n".utf8)
        let rsa = SSHKeyFixtures.rsa
        guest.agent[file: "/etc/ssh/ssh_host_rsa_key.pub"] = Data((rsa + "\n").utf8)

        let keys = try await guest.access(.linux).hostKeys(toPin: false)
        #expect(keys == [ed25519.key, try SSHPublicKey(line: rsa)])
    }

    @Test func authorizesTheKeyAsTheAccount() async throws {
        let guest = Guest()
        let home = try await guest.access(.linux).authorize(Self.line, as: "me")

        #expect(home == "/home/me")
        let command = try #require(guest.agent.commands.first)
        #expect(Array(command.arguments.prefix(2)) == ["/bin/sh", "-c"])
        #expect(command.arguments.last?.contains("authorized_keys") == true)
        #expect(command.user == "me")
        #expect(command.standardInput == Data((Self.line + "\n").utf8))
        #expect(guest.agent.commands.count == 1, "no restorecon without SELinux")
    }

    @Test func labelsTheKeyForSELinuxWhereItRuns() async throws {
        let guest = Guest()
        guest.agent[file: "/usr/sbin/restorecon"] = Data()
        _ = try await guest.access(.linux).authorize(Self.line, as: "me")

        let restorecon = try #require(guest.agent.commands.last)
        #expect(restorecon.arguments == ["/usr/sbin/restorecon", "-R", "/home/me/.ssh"])
        #expect(restorecon.user == nil, "as root")
    }

    @Test func namesAnAccountTheGuestDoesNotHave() async throws {
        let guest = Guest()
        guest.interceptRun.withLock {
            $0 = { command, _ in
                if command.user == "nobody" {
                    throw ServiceError.guestRequestFailed("there is no user \"nobody\"")
                }
            }
        }
        await #expect(throws: ServiceError.sshUnavailable("No account nobody in dev.")) {
            _ = try await guest.access(.linux).authorize(Self.line, as: "nobody")
        }
    }

    @Test func aFailedScriptSaysWhat() async throws {
        let guest = Guest(stdout: "", exitCode: 1)
        await #expect {
            _ = try await guest.access(.linux).authorize(Self.line, as: "me")
        } throws: { error in
            guard case ServiceError.sshUnavailable(let reason) = error else { return false }
            return reason.contains("authorized_keys") && reason.contains("exited with 1")
        }
    }

    @Test func waitsForALinuxGuestsHostKeysAndThenNamesOpenSSHServer() async throws {
        let guest = Guest()
        await #expect {
            _ = try await guest.access(.linux).hostKeys(toPin: false)
        } throws: { error in
            guard case ServiceError.sshUnavailable(let reason) = error else { return false }
            return reason.contains("openssh-server")
        }

        // The key comes once the guest has been asked for it once, within a wait no load outlasts.
        let late = try hostKey(2)
        let path = "/etc/ssh/ssh_host_ed25519_key.pub"
        let looked = guest.reads.withLock { $0.count { $0 == path } }
        guest.intercept.withLock {
            $0 = { request, agent in
                if case .readFile(path, _, _) = request, guest.reads.withLock({ $0.count { $0 == path } }) == looked + 2
                {
                    agent[file: path] = Data(late.line.utf8)
                }
                return nil
            }
        }
        let access = guest.access(.linux, timing: SSHAccess.Timing(hostKeyWait: .seconds(50), poll: .milliseconds(10)))
        #expect(try await access.hostKeys(toPin: false) == [late.key])
        #expect(guest.reads.withLock { $0.count { $0 == path } } == looked + 2, "found at the second look")
    }

    @Test func makesAMacOSGuestsHostKeysOnce() async throws {
        let guest = Guest()
        let made = try hostKey(3)
        guest.interceptRun.withLock {
            $0 = { command, agent in
                if command.arguments == ["/usr/bin/ssh-keygen", "-A"] {
                    agent[file: "/etc/ssh/ssh_host_ed25519_key.pub"] = Data(made.line.utf8)
                }
            }
        }
        #expect(try await guest.access(.macOS).hostKeys(toPin: true) == [made.key])
        let keygen = guest.agent.commands.filter { $0.arguments == ["/usr/bin/ssh-keygen", "-A"] }
        #expect(keygen.count == 1 && keygen.first?.user == nil)

        _ = try await guest.access(.macOS).hostKeys(toPin: true)
        #expect(guest.agent.commands.count == 1, "keys that exist are read")
    }

    @Test func letsCloudInitFinishBeforeALinuxPin() async throws {
        let guest = Guest()
        let key = try hostKey(4)
        guest.agent[file: "/etc/ssh/ssh_host_ed25519_key.pub"] = Data(key.line.utf8)

        #expect(try await guest.access(.linux).hostKeys(toPin: true) == [key.key])
        let wait = try #require(guest.agent.commands.first)
        #expect(wait.arguments == ["/usr/bin/cloud-init", "status", "--wait"])
        #expect(wait.user == nil && wait.timeout == Self.timing.hostKeyWait)

        _ = try await guest.access(.linux).hostKeys(toPin: false)
        #expect(guest.agent.commands.count == 1, "keys already pinned are compared at once")
    }

    @Test func readsAWindowsGuestsHostKeysWhereOpenSSHKeepsThem() async throws {
        let guest = Guest()
        let key = try hostKey(5)
        guest.agent[file: #"C:\ProgramData\ssh\ssh_host_ed25519_key.pub"#] = Data((FakeSSHKeys.line(5) + "\r\n").utf8)

        #expect(try await guest.access(.windows).hostKeys(toPin: true) == [key.key])
        #expect(guest.agent.commands.isEmpty)
    }

    // The script runs in /bin/sh as the guest's would, with HOME a folder of the test's.
    @Test func theUnixScriptAddsTheLineOnceOnALineOfItsOwn() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "osmates-ssh-script-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let agent = FakeGuestAgent { Self.run($0, home: home) }
        let control = FakeMachineControl(guest: agent)
        let access = SSHAccess(
            machine: "dev", system: .linux, timing: Self.timing, guest: { try await control.guest($0) },
            run: { try await agent.run($0) })
        let keys = home.appending(path: ".ssh/authorized_keys")

        for _ in 1...3 {
            #expect(try await access.authorize(Self.line, as: "me") == home.path)
        }
        #expect(try String(contentsOf: keys, encoding: .utf8) == Self.line + "\n")

        try Data("ssh-rsa AAAA x".utf8).write(to: keys)
        for _ in 1...3 {
            _ = try await access.authorize(Self.line, as: "me")
        }
        #expect(try String(contentsOf: keys, encoding: .utf8) == "ssh-rsa AAAA x\n\(Self.line)\n")

        // A new host name changes the comment, not the key (ADR-0235).
        _ = try await access.authorize(Self.line.replacing("osmates dev", with: "osmates build"), as: "me")
        #expect(try String(contentsOf: keys, encoding: .utf8) == "ssh-rsa AAAA x\n\(Self.line)\n")
    }

    static func run(_ command: GuestCommand, home: URL) -> GuestCommandResult {
        let process = Process()
        process.executableURL = URL(filePath: command.arguments[0])
        process.arguments = Array(command.arguments.dropFirst())
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        do {
            try process.run()
        } catch {
            return GuestCommandResult(exitCode: 127)
        }
        input.fileHandleForWriting.write(command.standardInput ?? Data())
        try? input.fileHandleForWriting.close()
        let printed = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return GuestCommandResult(exitCode: process.terminationStatus, standardOutput: printed)
    }

    @Test func givesMicrosoftsCommandsWhenOpenSSHServerIsMissingOrStopped() async throws {
        for (exitCode, command) in [
            (Int32(3), "Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0"), (4, "Start-Service sshd"),
        ] {
            let guest = Guest(stdout: "", exitCode: exitCode)
            await #expect {
                _ = try await guest.access(.windows).authorize(Self.line, as: "me")
            } throws: { error in
                guard case ServiceError.sshUnavailable(let reason) = error else { return false }
                return reason.contains("in an administrator PowerShell in dev, run: ") && reason.contains(command)
                    && reason.hasSuffix("; Set-NetFirewallRule -Name OpenSSH-Server-In-TCP -Profile Any.")
            }
        }
    }

    // Windows PowerShell writes its error as CLIXML: the reason has the error's words and none of the records.
    @Test func aFailedWindowsScriptSaysWhatWithoutPowerShellsRecords() async throws {
        let objs = #"<Objs Version="1.1.0.1" xmlns="http://schemas.microsoft.com/powershell/2004/04">"#
        let stderr =
            "#< CLIXML\r\n" + objs + #"<Obj S="progress" RefId="0"><MS><S N="Activity">Preparing</S></MS></Obj>"#
            + #"<S S="Error">Add-Content : Access is denied._x000D__x000A_</S></Objs>"#
        let guest = Guest(stdout: "", stderr: stderr, exitCode: 1)
        await #expect(
            throws: ServiceError.sshUnavailable(
                "The guest agent could not add OSMates' key to administrators_authorized_keys in dev: the command "
                    + "exited with 1: Add-Content : Access is denied.")
        ) {
            _ = try await guest.access(.windows).authorize(Self.line, as: "me")
        }
    }

    @Test func authorizesAWindowsAdministratorAsLocalSystem() async throws {
        let guest = Guest(stdout: "")
        let home = try await guest.access(.windows).authorize(Self.line, as: "me")

        #expect(home == "/C:/Users/me")
        let command = try #require(guest.agent.commands.first)
        #expect(
            Array(command.arguments.prefix(4)) == [
                "powershell.exe", "-NoProfile", "-NonInteractive", "-EncodedCommand",
            ])
        #expect(command.user == nil)
        #expect(command.standardInput == Data((Self.line + "\n").utf8))
        let encoded = try #require(command.arguments.last.flatMap { Data(base64Encoded: $0) })
        let script = try #require(String(data: encoded, encoding: .utf16LittleEndian))
        #expect(script.contains("administrators_authorized_keys"))
        #expect(script.contains("*S-1-5-32-544:F") && script.contains("*S-1-5-18:F"))
    }

    @Test(arguments: ["relative/home", "/home/d\u{1B}at", ""])
    func fallsBackToTheConventionalHome(_ printed: String) async throws {
        #expect(try await Guest(stdout: printed).access(.linux).authorize(Self.line, as: "me") == "/home/me")
        #expect(try await Guest(stdout: printed).access(.macOS).authorize(Self.line, as: "me") == "/Users/me")
    }
}

enum SSHKeyFixtures {
    static let rsa =
        "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQCa6lBkxgOck4Fw5WOdY55H1XMtFRzZPp2sFAORtb3uKcn93rS+SXo9f+khsxn9X41BzTqb3d"
        + "ep0bui8J0Ck0Sj1MTjHqqUTnyrgljA13Tb+vI3ND4AUH03uoyNQmTWcBZjjB9OzMn3GnOw5Vc5XRLZl6675dPu7YsVIcaYCBRP+xekrZvqw"
        + "tv+UH+RE6XLJkKvYlefForOogjiUCpf4CgjfbZ50vBiiwDushl1InWCIbfa0G2j1lyyLsLt61cqRRcPaaVOIuXLUSYe/GpoyFK+zMzQzVQAB"
        + "nYSFs8J/rBoeLsB47NtpTM9eDzDRIA5FZ0dnkSwvxl0Lugxwxi3bzrR root@fixture"
}
