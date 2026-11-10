import Foundation
import OSMatesDomain
import Testing

// A library Linux machine made with a language, region, zone and layout other than this Mac's and US shows them in
// localectl and timedatectl from its first start, and OSMates types nothing on that layout: keys are refused naming
// it, and auto pastes or says why it cannot. Fedora Cloud holds English locales alone, so it takes British English and
// refuses German (ADR-0165).
extension IntegrationTests {
    @Suite struct LinuxLocale {
        let environment = IntegrationEnvironment.current

        static func locale(of image: String) -> (language: String, region: String, lang: String) {
            image == "fedora-44" ? ("en", "GB", "en_GB.UTF-8") : ("de", "DE", "de_DE.UTF-8")
        }

        @Test(.timeLimit(.minutes(60)), arguments: ["debian-13", "ubuntu-26.04", "fedora-44"])
        func setsTheLocaleZoneAndKeyboard(of image: String) async throws {
            let environment = try #require(environment)
            let name = "it-locale-\(image.prefix { $0 != "-" })-\(UUID().uuidString.prefix(8).lowercased())"
            let locale = Self.locale(of: image)
            if image == "fedora-44" {
                let german = environment.failure([
                    "vm", "create", name, "--image", image, "--language", "de", "--region", "DE",
                ])
                #expect(german?.contains("The image has locales of en only") == true, "\(german ?? "created")")
                #expect((try? environment.info(of: name).configuration) == nil)
            }
            let created = try environment.run(
                environment.cli, "vm", "create", name, "--image", image, "--memory", "2G", "--disk", "8G",
                "--display", "1024x768", "--language", locale.language, "--region", locale.region, "--time-zone",
                "Europe/Berlin", "--keyboard", "de", timeout: .seconds(2700))
            defer { environment.remove(name) }
            #expect(
                created.contains(
                    "Its cloud-init was given locale \(locale.lang), time zone Europe/Berlin, keyboard de."))
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")

            let localectl = try environment.guestOutput(name, "localectl", "status")
            #expect(localectl.contains("LANG=\(locale.lang)"), "\(localectl)")
            #expect(localectl.contains(/X11 Layout: de\b/), "\(localectl)")
            let zone = try environment.guestOutput(name, "timedatectl", "show", "--property", "Timezone", "--value")
            #expect(zone == "Europe/Berlin")
            // glibc generated the locale, or has it from a language pack.
            let locales = try environment.guestOutput(name, "locale", "-a")
            #expect(
                locales.lowercased().contains(locale.lang.lowercased().replacingOccurrences(of: "utf-8", with: "utf8")),
                "\(locales)")

            let info = try environment.info(of: name)
            #expect(info.agent?.locale?.locale == locale.lang)
            #expect(info.agent?.locale?.layout == "de")
            #expect(info.agent?.locale?.timeZone == "Europe/Berlin")
            #expect(info.configuration?.source?.linuxLocale?.keyboards == ["de"])
            #expect(
                try environment.stored(name).spec(in: MachineBundle(url: URL(filePath: "/"))).guestKeyboards == ["de"])

            // keys types nothing on de; auto pastes, or names why it cannot where no desktop holds a clipboard.
            let keys = environment.failure(["vm", "type", name, "--method", "keys", "yz"])
            #expect(keys?.contains("uses the keyboard layout") == true, "\(keys ?? "it typed")")
            #expect(keys?.contains("types only on the US layout") == true, "\(keys ?? "it typed")")
            let screen = try environment.run(environment.cli, "vm", "text", name)
            #expect(!screen.contains("zy"), "the console shows de's letters for the US keys")
            if let auto = environment.failure(["vm", "type", name, "yz"]) {
                #expect(!auto.contains("uses the keyboard layout"), "auto went on to paste: \(auto)")
            }
        }
    }
}
