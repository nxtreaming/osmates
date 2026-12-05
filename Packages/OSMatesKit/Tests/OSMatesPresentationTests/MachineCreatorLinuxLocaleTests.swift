import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// A Linux machine's form starts at this Mac's language, region, time zone and keyboard, which send nothing, and checks
// a region against the Mac's language, as osmatesd does (ADR-0165).
extension MachineCreatorModelTests {
    func linuxModel() async throws -> MachineCreatorModel {
        let model = MachineCreatorModel(
            service: service, jobs: jobs, templates: try await supervisor.templates(), host: .fake,
            taken: MachineNameIndex(taken: []),
            defaultUser: "me", timing: MachineCreatorModel.Timing(estimateDelay: .milliseconds(10)),
            hostLocaleSource: FakeHostLocale())
        await model.load()
        try choose("debian-13", in: model)
        return model
    }

    @Test func linuxStartsAtThisMacsLocale() async throws {
        let model = try await linuxModel()
        #expect(model.request?.locale == nil)
        #expect(model.linuxDefaults?.locale == "en_US.UTF-8" && model.linuxDefaults?.localeSource == .macLanguage)
        #expect(model.linuxDefaults?.keyboards == ["us"])
        #expect(model.linuxLanguageChoices.contains("de") && model.linuxLanguageChoices.contains("vi"))
        #expect(model.linuxKeyboardChoices.contains { $0.layout == "us(dvorak)" })
    }

    @Test func linuxSendsWhatIsChosenAndChecksItOnThisMac() async throws {
        let model = try await linuxModel()
        model.linuxLanguage = "de"
        model.linuxKeyboard = "de"
        model.linuxTimeZone = "Europe/Berlin"
        #expect(
            model.request?.locale
                == LocaleChoices(languages: ["de"], keyboards: ["de"], timeZone: "Europe/Berlin"))
        #expect(model.problems(for: .language).isEmpty)
        model.linuxLanguage = nil
        model.linuxRegion = "DE"
        // This Mac's English has no locale in Germany.
        #expect(
            model.problems(for: .region) == [
                MachineRequestProblem(.region, .unknownLinuxLocale("en_DE", regions: LinuxLocales.regions(of: "en")))
            ])
        try choose("macos", in: model)
        #expect(model.request?.locale == nil, "another system leaves them")
    }

    // Fedora Cloud holds English locales alone, so the form offers those and checks a language against them.
    @Test func fedoraOffersItsEnglishLocalesOnly() async throws {
        let model = try await linuxModel()
        try choose("fedora-44", in: model)
        #expect(model.linuxLanguageChoices == ["en"])
        #expect(model.linuxDefaults?.locale == "en_US.UTF-8")
        model.linuxLanguage = "de"
        #expect(
            model.problems(for: .language) == [
                MachineRequestProblem(.language, .linuxLanguageNotInImage("de", languages: ["en"]))
            ])
    }

    // Ubuntu Server's ISO is a choice of its own, headless, whose installer takes the form's locale (ADR-0173).
    @Test func ubuntuServerFromItsISOTakesTheLocaleAndNoUserData() async throws {
        let model = try await linuxModel()
        try choose("ubuntu-26.04-server-iso", in: model)
        #expect(model.template?.installer == .ubuntuServer && model.template?.isDesktop == false)
        #expect(model.display == nil && model.template?.takesUserData == false)
        model.linuxLanguage = "de"
        model.linuxKeyboard = "de"
        model.linuxTimeZone = "Europe/Berlin"
        #expect(model.request?.image == "ubuntu-26.04-server-iso" && model.request?.userData == nil)
        #expect(
            model.request?.locale
                == LocaleChoices(languages: ["de"], keyboards: ["de"], timeZone: "Europe/Berlin"))
        #expect(model.request?.memorySize == 4 << 30 && model.request?.diskSize == 32 << 30)
    }

    // Fedora Server's DVD is a choice of its own too, and offers every language, unlike Fedora Cloud (ADR-0173).
    @Test func fedoraServerFromItsISOTakesAnyLocaleAndNoUserData() async throws {
        let model = try await linuxModel()
        try choose("fedora-44-server-iso", in: model)
        #expect(model.template?.installer == .fedoraServer && model.template?.isDesktop == false)
        #expect(model.display == nil && model.template?.takesUserData == false)
        #expect(model.linuxLanguageChoices.contains("de") && model.linuxLanguageChoices.contains("vi"))
        model.linuxLanguage = "de"
        model.linuxKeyboard = "de"
        model.linuxTimeZone = "Europe/Berlin"
        #expect(model.problems(for: .language).isEmpty)
        #expect(model.request?.image == "fedora-44-server-iso" && model.request?.userData == nil)
        #expect(
            model.request?.locale
                == LocaleChoices(languages: ["de"], keyboards: ["de"], timeZone: "Europe/Berlin"))
    }
}
