import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// A French machine of its own: French menus, AZERTY's letters and shortcuts, dead keys, and the login window's refusal.
// It installs from OSMATES_MACOS_IPSW and runs only with OSMATES_MACOS_LOCALE=1, after the suite, when the disk allows
// a second install (ADR-0125).
extension IntegrationTests {
    @Suite(
        .enabled(
            if: MacOSBase.Settings.current.ipsw != nil
                && IntegrationEnvironment.setting("OSMATES_MACOS_LOCALE") == "1",
            "Set OSMATES_MACOS_IPSW and OSMATES_MACOS_LOCALE=1."))
    struct MacOSLocale {
        let environment = IntegrationEnvironment.current
        static let password = "osmates-test"

        @Test(.timeLimit(.minutes(150))) func setsUpAnotherLanguage() async throws {
            let environment = try #require(environment)
            let ipsw = try #require(MacOSBase.Settings.current.ipsw)
            let name = "it-macos-locale-\(UUID().uuidString.prefix(6).lowercased())"
            defer { environment.remove(name) }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let machine = try decoder.decode(
                MachineConfiguration.self,
                from: Data(
                    IntegrationEnvironment.run(
                        environment.cli,
                        ["vm", "create", name, "--image", "macos"] + (ipsw == "latest" ? [] : ["--ipsw", ipsw])
                            + [
                                "--password-stdin", "--json", "--language", "fr-FR", "--region", "FR", "--time-zone",
                                "Europe/Paris", "--keyboard", "French",
                            ],
                        input: Self.password + "\n", timeout: .seconds(ipsw == "latest" ? 7200 : 2700)
                    ).utf8))
            let user = machine.account.user
            let locale = try #require(machine.source?.macOSLocale)
            #expect(locale.keyboardLayouts == ["com.apple.keylayout.French"] && locale.locale == "fr_FR")
            #expect(locale.notSet?.isEmpty == true, "\(String(describing: locale.notSet))")

            for round in ["after the first start", "after a restart"] {
                if round == "after a restart" {
                    try await environment.stopsAndWaits(name)
                }
                try environment.run(environment.cli, "vm", "start", name)
                #expect(
                    try await environment.eventually(timeout: .seconds(600)) {
                        try environment.screenText(of: name).contains("Fichier")
                    }, "Finder's French menu bar \(round)")
                try environment.run(
                    environment.cli, "agents", "allow", IntegrationEnvironment.runner, "--vm", name, "--scope",
                    "observe", "--for", "24h", "--replace")
                let session = try MCPSession(environment: environment, machine: name, allowing: false)
                let info = MCPSession.text(of: try session.call("vm_info", ["vm": name]))
                session.close()
                for part in ["Europe/Paris", "fr-FR", "fr_FR", "com.apple.keylayout.French"] {
                    #expect(info.contains(part), "vm_info \(round) lacks \(part): \(info)")
                }
                let asUser = ["--user", user]
                let languages = try environment.guestOutput(
                    name, options: asUser, "defaults", "read", "-g", "AppleLanguages")
                #expect(languages.contains("fr-FR"), "AppleLanguages \(round): \(languages)")
                #expect(
                    try environment.guestOutput(name, options: asUser, "defaults", "read", "-g", "AppleLocale")
                        == "fr_FR")
                let zone = try environment.guestOutput(name, options: asUser, "date", "+%Z")
                #expect(["CET", "CEST"].contains(zone), "the zone \(round): \(zone)")
            }
            try environment.allowAgents(on: name)

            // Terminal in the account's session, as root asks launchd; then text through AZERTY, dead keys included.
            let uid = try environment.guestOutput(name, "id", "-u", user)
            _ = try environment.guestOutput(name, "launchctl", "asuser", uid, "/usr/bin/open", "-a", "Terminal")
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.screenText(of: name).contains("\(user)@")
                }, "Terminal's prompt")
            let marker = "mg11^`~" + SeededText.printable(count: 24, seed: 125).filter { !"'\"\\$`!".contains($0) }
            try environment.run(
                environment.cli, "vm", "type", name, "--method", "keys", "echo '\(marker)' > /tmp/mg11.txt\\n")
            #expect(
                try await environment.eventually(timeout: .seconds(10)) {
                    (try? environment.guestOutput(name, "cat", "/tmp/mg11.txt")) == marker
                }, "the marker typed through AZERTY")
            // auto pastes what AZERTY lacks, through ⌘V on AZERTY's V; only a paste puts these characters there.
            let pasted = "ß€漢"
            try environment.run(
                environment.cli, "vm", "type", name, "--method", "auto", "echo \(pasted) > /tmp/mg11-paste.txt")
            try environment.run(environment.cli, "vm", "key", name, "return")
            #expect(
                try await environment.eventually(timeout: .seconds(10)) {
                    (try? environment.guestOutput(name, "cat", "/tmp/mg11-paste.txt")) == pasted
                }, "the text auto pasted")
            // ⌘W goes to AZERTY's W, the Z position, and closes Terminal's window.
            try environment.run(environment.cli, "vm", "key", name, "cmd+w")
            #expect(
                try await environment.eventually(timeout: .seconds(20)) {
                    try !environment.screenText(of: name).contains("\(user)@")
                }, "cmd+w on AZERTY")

            // The login window: nothing reads its layout, so a sign-in is refused and nothing is typed.
            _ = try environment.exec(name, ["launchctl", "bootout", "gui/\(uid)"])
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    let state = try environment.run(environment.cli, "vm", "info", name, "--json")
                    let info = try decoder.decode(MachineInfo.self, from: Data(state.utf8))
                    return info.agent?.session?.showsLoginScreen == true
                }, "the login window")
            let refused = environment.failure(["vm", "sign-in", name])
            #expect(refused?.contains("Sign in at the machine's window.") == true, "\(refused ?? "it typed")")
        }
    }
}
