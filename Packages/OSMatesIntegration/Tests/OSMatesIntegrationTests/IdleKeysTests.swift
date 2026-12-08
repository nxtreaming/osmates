import Foundation
import OSMatesDomain
import Testing

// Keys after a minute without one, on the desktop and at the sign-in screen, through the engine's USB keyboard and
// Virtualization.framework's. Windows' sign-in screen goes back to its lock screen after about 35 seconds without
// input, and the keys that lift it never reach the password box; pointer moves through the minute keep the box up
// while the keyboard idles, which tells the two apart.
enum IdleKeys {
    static let minute = Duration.seconds(65)
    static let moveInterval = Duration.seconds(10)
    static let typed = "idle keys 1"

    // Two points the pointer goes between, clear of the sign-in screen's controls.
    static func movesThePointer(
        for duration: Duration, of machine: String, in environment: IntegrationEnvironment
    ) async throws {
        let end = ContinuousClock.now + duration
        var moves = 0
        while ContinuousClock.now < end {
            try environment.run(environment.cli, "vm", "move", machine, moves % 2 == 0 ? "100" : "120", "100")
            moves += 1
            try await Task.sleep(for: min(moveInterval, end - ContinuousClock.now))
        }
    }
}

extension IntegrationTests.Windows {
    // The sign-in screen's box shows its placeholder; the lock screen shows the clock and the date instead, and a
    // refused password says "The password is incorrect".
    func showsThePasswordBox(_ name: String, in environment: IntegrationEnvironment) throws -> Bool {
        try environment.screenLines(of: name).contains { $0.text.contains("Password") }
    }

    func isSignedIn(_ name: String, in environment: IntegrationEnvironment) throws -> Bool {
        try environment.run(environment.cli, "vm", "info", name).contains(" is signed in")
    }

    // tsdiscon keeps the account's session and shows the sign-in screen, its lock screen first.
    func showsTheSignInScreen(_ name: String, in environment: IntegrationEnvironment) async throws {
        try environment.run(environment.cli, "vm", "exec", name, "--desktop", "--", "tsdiscon.exe")
        try #require(
            try await environment.eventually(timeout: .seconds(60)) {
                try environment.run(environment.cli, "vm", "info", name).contains("Screen: the login screen shows")
            }, "disconnecting did not reach the login screen")
    }

    // Control lifts the lock screen and types nothing (ADR-0145). The agent reports the login screen before LogonUI
    // takes keys, and a Control in between is lost, so it goes again each round until the box shows.
    func liftsTheLockScreen(_ name: String, in environment: IntegrationEnvironment) async throws {
        try #require(
            try await environment.eventually(timeout: .seconds(30), every: .seconds(3)) {
                if try showsThePasswordBox(name, in: environment) { return true }
                try environment.run(environment.cli, "vm", "key", name, "control")
                return false
            }, "the password box: \((try? environment.screenText(of: name)) ?? "")")
    }

    func typesThePassword(_ name: String, in environment: IntegrationEnvironment) throws {
        try environment.run(environment.cli, "vm", "type", name, "--method", "keys", Self.password)
        try environment.run(environment.cli, "vm", "key", name, "return")
    }

    // A password that arrived in part leaves "The password is incorrect" with OK holding the keyboard, which Return
    // dismisses; `vm sign-in` replaces what the box holds.
    func signsInAgain(_ name: String, in environment: IntegrationEnvironment) async throws {
        var last = ""
        for _ in 1...3 {
            last = (try? environment.run(environment.cli, "vm", "sign-in", name)) ?? last
            if last.hasPrefix("Verified") { return }
            try environment.run(environment.cli, "vm", "key", name, "return")
            try await Task.sleep(for: .seconds(2))
        }
        Issue.record("the sign-in after the step's own: \(last)")
    }

    // The engine's keyboard after a minute without input: the recorder's text box on the desktop takes every key, the
    // first among them; at the sign-in screen the password reaches the box after a minute of pointer moves without a
    // key; after a minute without any input, when the lock screen is back, plain `vm type` waits for the box itself
    // and every key of the password arrives (ADR-0145).
    func typesAfterAMinuteWithoutKeys(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let script = environment.workDirectory.appending(path: "\(name)-keys.ps1")
        try Data(Self.keyRecorder.utf8).write(to: script)
        defer { try? FileManager.default.removeItem(at: script) }
        try environment.run(environment.cli, "vm", "copy", script.path, "\(name):\(Self.recorderPath)")
        try await records(name, layout: "00000409", in: environment)
        try await Task.sleep(for: IdleKeys.minute)
        try environment.run(environment.cli, "vm", "type", name, "--method", "keys", IdleKeys.typed)
        var text = ""
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                text = try recorded(name, in: environment)
                return text == IdleKeys.typed
            }, "the desktop after a minute without input: \(Self.firstDifference(text, IdleKeys.typed))")
        _ = try environment.guestOutput(
            name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command",
            "Get-Process powershell | ? MainWindowTitle -eq 'OSMates keys' | Stop-Process -Force")

        try await showsTheSignInScreen(name, in: environment)
        try await liftsTheLockScreen(name, in: environment)
        try await IdleKeys.movesThePointer(for: IdleKeys.minute, of: name, in: environment)
        if try showsThePasswordBox(name, in: environment) {
            try typesThePassword(name, in: environment)
            let typedIn = try await environment.eventually(timeout: .seconds(60)) {
                try isSignedIn(name, in: environment)
            }
            #expect(typedIn, "the password typed after a minute of pointer moves without a key")
            if !typedIn {
                try await signsInAgain(name, in: environment)
            }
        } else {
            run.note("pointer moves did not keep the password box up through the minute")
            try await signsInAgain(name, in: environment)
        }

        try await showsTheSignInScreen(name, in: environment)
        try await liftsTheLockScreen(name, in: environment)
        try await Task.sleep(for: IdleKeys.minute)
        let showedTheBox = try showsThePasswordBox(name, in: environment)
        try typesThePassword(name, in: environment)
        let arrived = try await environment.eventually(timeout: .seconds(30)) { try isSignedIn(name, in: environment) }
        run.note(
            "after a minute without input the sign-in screen showed "
                + "\(showedTheBox ? "the password box" : "its lock screen"), and the password typed then "
                + (arrived ? "signed in" : "did not"))
        #expect(arrived, "the password typed with vm type after a minute without input")
        if !arrived {
            try await signsInAgain(name, in: environment)
        }
        try await run.showsTheDesktop()
    }
}

extension IntegrationTests.MacOS {
    // Virtualization.framework's keyboard after a minute without input: Terminal takes every key, the first among
    // them; at the lock screen the password typed after a minute of pointer moves unlocks it, and `vm sign-in` does
    // after a minute without any input.
    func typesAfterAMinuteWithoutKeys(_ screen: MacScreen, user: String) async throws {
        let (environment, name) = (screen.environment, screen.machine)
        func showsTerminal() throws -> Bool {
            MacScreenText.showsPrompt(of: user, in: try screen.lines())
        }
        try environment.run(
            environment.cli, "vm", "type", name, "--method", "keys", "cat > /tmp/osmates-idle.txt\\n")
        try await Task.sleep(for: IdleKeys.minute)
        try environment.run(environment.cli, "vm", "type", name, "--method", "keys", IdleKeys.typed)
        try environment.run(environment.cli, "vm", "key", name, "return", "ctrl+d")
        var text = ""
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                text = try environment.guestOutput(name, "cat", "/tmp/osmates-idle.txt")
                return text == IdleKeys.typed
            }, "Terminal after a minute without input: \(text)")

        try environment.run(environment.cli, "vm", "key", name, "ctrl+cmd+q")
        try #require(
            try await environment.eventually(timeout: .seconds(60)) { try !showsTerminal() }, "the lock screen")
        try await IdleKeys.movesThePointer(for: IdleKeys.minute, of: name, in: environment)
        try environment.run(environment.cli, "vm", "type", name, "--method", "keys", Self.password)
        try environment.run(environment.cli, "vm", "key", name, "return")
        let unlocked = try await environment.eventually(timeout: .seconds(60)) { try showsTerminal() }
        #expect(unlocked, "the password typed after a minute of pointer moves without a key")
        if !unlocked {
            _ = try? environment.run(environment.cli, "vm", "sign-in", name, "--locked")
            #expect(try await environment.eventually(timeout: .seconds(60)) { try showsTerminal() }, "the desktop")
        }

        try environment.run(environment.cli, "vm", "key", name, "ctrl+cmd+q")
        try #require(
            try await environment.eventually(timeout: .seconds(60)) { try !showsTerminal() }, "the lock screen")
        try await Task.sleep(for: IdleKeys.minute)
        let signedIn = try environment.run(environment.cli, "vm", "sign-in", name, "--locked")
        #expect(signedIn.hasPrefix("Unverified: The password was typed"), "\(signedIn)")
        #expect(
            try await environment.eventually(timeout: .seconds(60)) { try showsTerminal() },
            "the desktop after a sign-in that followed a minute without input")
    }
}
