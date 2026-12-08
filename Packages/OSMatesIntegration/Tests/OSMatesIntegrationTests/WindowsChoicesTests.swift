import Foundation
import OSMatesDomain
import OSMatesImages
import OSMatesIntegrationSupport
import OSMatesTesting
import Testing

// Text typed on the guest's layout, and a machine installed with an edition, region, keyboard and zone chosen
// (ADR-0115).
extension IntegrationTests.Windows {
    // typing-layouts: with the KeyRecorder's French layout in the foreground, the agent reports it and keys type French
    // text with a dead key, AltGr and Shift, and every printable ASCII character; auto pastes what French types only by
    // composing or lacks; then every printable ASCII character on German, and US.
    func typesOnTheGuestsLayouts(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let script = environment.workDirectory.appending(path: "\(name)-keys.ps1")
        try Data(Self.keyRecorder.utf8).write(to: script)
        defer { try? FileManager.default.removeItem(at: script) }
        try environment.run(environment.cli, "vm", "copy", script.path, "\(name):\(Self.recorderPath)")
        let since = Date.now

        try await records(name, layout: "0000040C", in: environment)
        let french = "azqw AZQW 1234 @^~ é"
        try environment.run(environment.cli, "vm", "type", name, "--method", "keys", french)
        var text = ""
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                text = try recorded(name, in: environment)
                return text == french
            }, "\(text)")
        let pressed = try hooked(name, in: environment).filter { !$0.isUp && !$0.isModifier }.map(\.scanCode)
        #expect(Array(pressed.prefix(4)) == [0x10, 0x11, 0x1E, 0x2C], "a, z, q and w at AZERTY's places: \(pressed)")
        try environment.run(environment.cli, "vm", "type", name, "êß")
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                text = try recorded(name, in: environment)
                return text == french + "êß"
            }, "auto pastes what French cannot type: \(text)")
        do {
            _ = try environment.run(environment.cli, "vm", "type", name, "--method", "keys", "ê")
            Issue.record("keys typed a composed letter")
        } catch let failure as CommandFailure {
            #expect(failure.output.contains("Nothing was typed"), "\(failure.output)")
        }
        // A dead key then Space must compose the character it shows, or a password would type wrong (ADR-0115).
        let ascii = String((0x20...0x7E).map { Character(Unicode.Scalar(UInt8($0))) })
        try environment.run(environment.cli, "vm", "type", name, "--method", "keys", ascii)
        #expect(
            try await environment.eventually(timeout: .seconds(20)) {
                text = try recorded(name, in: environment)
                return text == french + "êß" + ascii
            }, "French types printable ASCII: \(text)")
        let logged = try environment.run(
            URL(filePath: "/usr/bin/log"), "show", "--start", Self.logDate(since), "--style", "compact", "--predicate",
            "subsystem == \"com.osmates.OSMates\" AND category == \"guest-agent\" AND eventMessage BEGINSWITH \"keyboard/layout\""
        )
        print("Windows setup layouts: \(logged.split(separator: "\n").suffix(3).joined(separator: " | "))")
        #expect(logged.contains("040C"), "the worker logs the French layout")

        try await records(name, layout: "00000407", in: environment)
        try environment.run(environment.cli, "vm", "type", name, "--method", "keys", ascii)
        #expect(
            try await environment.eventually(timeout: .seconds(20)) {
                text = try recorded(name, in: environment)
                return text == ascii
            }, "German types printable ASCII: \(text)")

        try await records(name, layout: "00000409", in: environment)
        let us = "Hello, @#~ World 42!"
        try environment.run(environment.cli, "vm", "type", name, "--method", "keys", us)
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                text = try recorded(name, in: environment)
                return text == us
            }, "\(text)")
        _ = try environment.guestOutput(
            name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command",
            "Get-Process powershell | ? MainWindowTitle -eq 'OSMates keys' | Stop-Process -Force")
    }

    static func logDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    // A line `<tag>=<tip>,<tip>` per language; an empty field after `=` is a language without a keyboard.
    static func languageList(_ text: String) -> [(tag: String, keyboards: [String])]? {
        let entries = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.map { $0.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false) }
        guard !entries.isEmpty,
            entries.allSatisfy({ $0.count == 2 && !$0[0].isEmpty && !$0.contains { $0.contains(" ") } })
        else { return nil }
        return entries.map { (tag: String($0[0]), keyboards: $0[1].split(separator: ",").map(String.init)) }
    }

    @Test(arguments: [
        ("en-US=0409:0000040C", ["en-US"], ["0409:0000040C"]),
        ("en-US=0409:0000040C\r\nen-DE=", ["en-US", "en-DE"], ["0409:0000040C"]),
        ("en-US=0409:0000040C\r\nde-DE=0407:00000407", ["en-US", "de-DE"], ["0409:0000040C", "0407:00000407"]),
        ("en-US=0409:0000040C\nen-GB=0809:00000407\n", ["en-US", "en-GB"], ["0409:0000040C", "0809:00000407"]),
    ])
    func readsTheLanguageList(text: String, tags: [String], keyboards: [String]) throws {
        let list = try #require(Self.languageList(text))
        #expect(list.map { $0.tag } == tags && list.flatMap { $0.keyboards } == keyboards)
    }

    // Each language's members joined into one line, as a pipeline over the list gives them, is no list.
    @Test func refusesWhatIsNoLanguageList() {
        for text in ["en-US 0409:0000040C", "en-US en-GB=0409:0000040C,0809:00000407", "=0409:0000040C", ""] {
            #expect(Self.languageList(text) == nil, "\(text)")
        }
    }

    // install-choices, from the ISO, Education with region en-DE, only the French keyboard and the
    // Mac's zone, on a machine of its own while the run's is stopped; deleted at the end.
    func installsTheChoices(_ run: WindowsRun) async throws {
        let environment = run.environment
        let iso = try #require(run.iso, "install-choices needs OSMATES_WINDOWS_ISO")
        try await run.stops()
        let name = "win-choices"
        // a, q, z, w, m and 1 sit elsewhere on AZERTY than on US.
        let password = "Aqzwm1-osm"
        defer { environment.remove(name) }

        // Home needs the person's key: refused before anything is recorded or copied.
        do {
            _ = try IntegrationEnvironment.run(
                environment.cli,
                [
                    "vm", "create", "\(name)-h", "--image", "windows", "--iso", iso.path, "--edition", "home",
                    "--password-stdin",
                ],
                input: password + "\n", timeout: .seconds(60))
            Issue.record("Home without a key was not refused")
        } catch let failure as CommandFailure {
            #expect(failure.status == 65 && failure.output.contains("product key"), "\(failure.output)")
        }
        #expect(try !environment.run(environment.cli, "vm", "list").contains("\(name)-h"))

        let created = try run.decoder.decode(
            MachineDetails.self,
            from: Data(
                IntegrationEnvironment.run(
                    environment.cli,
                    [
                        "vm", "create", name, "--image", "windows", "--iso", iso.path, "--user",
                        WindowsBaseManifest.account, "--password-stdin", "--edition", "education", "--region", "en-DE",
                        "--keyboard", "0000040C", "--json",
                    ],
                    input: password + "\n", timeout: .seconds(3600)
                ).utf8))
        let zone = try #require(WindowsTimeZones.windowsID(forIANA: TimeZone.current.identifier))
        let setup = try #require(created.source?.windows)
        #expect(
            setup.edition == "Education" && setup.region == "en-DE" && setup.keyboards == ["0409:0000040C"]
                && setup.timeZone == zone)
        // The build osmatesd recorded is the one the ISO holds, read here in under 2 s.
        let reading = ContinuousClock.now
        let media = try await WindowsMediaReader.inThisProcess.read(try FileHandle(forReadingFrom: iso)).result()
        #expect(ContinuousClock.now - reading < .seconds(2), "the ISO's read took \(ContinuousClock.now - reading)")
        #expect(setup.build == media.version && media.installable.allSatisfy { $0.architecture == WindowsImage.arm64 })
        let bundle = MachineBundle(library: WindowsLibrary.folder, id: created.id)
        let offset = try #require(setup.clockOffset(at: .now)).seconds
        #expect(abs(try Self.clock(at: bundle.realTimeClock) - offset) <= 2, "the clock at \(zone)'s offset")

        try await run.startsAlone(name, "--wait", "agent")
        let edition = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "(Get-ItemProperty 'HKLM:\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion').EditionID")
        #expect(edition == "Education", "the first logon's upgrade: \(edition)")
        let info = try environment.run(environment.cli, "vm", "info", name)
        #expect(info.contains("Windows 11 Education, chosen at creation"), "\(info)")
        let language = try #require(created.source?.windows?.language)
        #expect(
            try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", "(Get-WinSystemLocale).Name")
                == language)
        #expect(
            try await environment.eventually(timeout: .seconds(600)) { try showsTheDesktop(name, in: environment) })
        // The account's format and home location, against .NET's GeoId for the region's country; its LCID is a note.
        let country = try #require(setup.region.split(separator: "-").last.map(String.init))
        let format = try environment.guestOutput(
            name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command",
            "$i = Get-ItemProperty 'HKCU:\\Control Panel\\International'; \"$($i.LocaleName) "
                + "$((Get-WinHomeLocation).GeoId) $([System.Globalization.RegionInfo]::new('\(country)').GeoId) "
                + "$($i.Locale)\"")
        print("Windows setup install-choices: LocaleName, GeoId, the region's GeoId and Locale: \(format)")
        let fields = format.split(separator: " ").map(String.init)
        #expect(fields.count >= 3 && fields[0] == setup.region && fields[1] == fields[2], "\(format)")
        // Other languages may show, but only the chosen keyboards; the list is one object, so foreach takes each.
        let languages = try environment.guestOutput(
            name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command",
            "foreach ($l in Get-WinUserLanguageList) { \"$($l.LanguageTag)=$($l.InputMethodTips -join ',')\" }")
        print("Windows setup install-choices: languages \(languages.split(whereSeparator: \.isNewline))")
        let list = try #require(Self.languageList(languages), "each language with its keyboards: \(languages)")
        #expect(list.first?.tag == setup.language, "the display language first: \(languages)")
        #expect(
            Set(list.flatMap { $0.keyboards }) == Set(setup.keyboards), "the chosen keyboards alone: \(languages)")
        #expect(
            try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", "(Get-TimeZone).Id") == zone)

        // The sign-in screen, then the lock screen, types the password on AZERTY.
        _ = try environment.guestOutput(name, options: ["--desktop"], "shutdown.exe", "/l")
        try await Task.sleep(for: .seconds(10))
        let signedIn = try environment.run(environment.cli, "vm", "sign-in", name)
        #expect(signedIn.hasPrefix("Verified:"), "the sign-in screen: \(signedIn)")
        try environment.run(environment.cli, "vm", "key", name, "cmd+l")
        try await Task.sleep(for: .seconds(5))
        let unlocked = try environment.run(environment.cli, "vm", "sign-in", name)
        #expect(unlocked.hasPrefix("Verified:"), "the lock screen: \(unlocked)")
        let culture = try environment.guestOutput(
            name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command", "(Get-Culture).Name")
        print("Windows setup install-choices: the culture after signing in again: \(culture)")
        #expect(culture == setup.region, "the culture of a session after the first: \(culture)")
        // The first logon copies the account's settings to the sign-in screen, whose account is .DEFAULT.
        let welcome = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "(Get-ItemProperty 'Registry::HKEY_USERS\\.DEFAULT\\Control Panel\\International').LocaleName")
        print("Windows setup install-choices: the sign-in screen's format: \(welcome)")
        #expect(welcome == setup.region, "the sign-in screen's format: \(welcome)")

        // Notepad: text on French keys, and an agent's Ctrl+A selects all on AZERTY.
        _ = try environment.exec(
            name, ["explorer.exe", "shell:AppsFolder\\Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"],
            options: ["--desktop"])
        let document = try await notepadsDocument(name, in: environment)
        _ = try environment.act(name, document.ref, "focus")
        let typed = "Bonjour azerty 1234 @"
        try environment.run(environment.cli, "vm", "type", name, "--method", "keys", typed)
        #expect(try await settledText(of: document, in: name, environment: environment) == typed)
        try environment.run(environment.cli, "vm", "key", name, "ctrl+a", "delete")
        #expect(try await settledText(of: document, in: name, environment: environment).isEmpty)
        _ = try? environment.exec(name, ["taskkill.exe", "/f", "/im", "Notepad.exe"])

        // ADR-0065 in the chosen zone: W32Time off, a stop and a start, and no change of the boot past 2.5 s.
        _ = try environment.guestOutput(name, "sc.exe", "config", "W32Time", "start=", "disabled")
        try environment.run(environment.cli, "vm", "stop", name)
        #expect(
            try await environment.eventually(timeout: .seconds(300)) {
                try environment.run(environment.cli, "vm", "info", name).contains("is stopped")
            })
        #expect(abs(try Self.clock(at: bundle.realTimeClock) - offset) <= 2)
        try await run.startsAlone(name, "--wait", "agent")
        var records: [ClockRecord] = []
        #expect(
            try await environment.eventually(timeout: .seconds(300)) {
                records = (try? clockRecords(Self.recordsOfTheBoot, of: name, in: environment)) ?? []
                return records.contains(where: \.isClockChange)
            })
        let changes = records.compactMap(\.change)
        print("Windows setup install-choices: the boot's clock changes \(changes) ms.")
        #expect(changes.allSatisfy { abs($0) <= 2500 }, "\(changes)")
        try environment.run(environment.cli, "vm", "stop", name)
    }
}
