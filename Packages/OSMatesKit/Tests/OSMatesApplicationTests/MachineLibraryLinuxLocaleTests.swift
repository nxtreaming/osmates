import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A Linux machine's cloud-init takes the locale osmatesd resolved when its creation began; a clone's seed has none
// (ADR-0165).
extension MachineLibraryTests {
    @Test func aLinuxCreationRecordsTheLocaleAndItsSeedCarriesIt() async throws {
        var request = request()
        request.locale = LocaleChoices(languages: ["de"], keyboards: ["de"], timeZone: "Europe/Berlin")
        let creation = try await library.beginCreation(request, file: nil)
        let given = LinuxLocale(locale: "de_DE.UTF-8", timeZone: "Europe/Berlin", keyboards: ["de"])
        #expect(creation.linuxLocale == given)
        #expect(try await library.creations().first?.linuxLocale == given)

        let machine = try await library.finishLinuxCreation(creation) { _ in }
        #expect(machine.source?.linuxLocale == given)
        #expect(await store.seeds[machine.id]?.locale == given)
        #expect(machine.spec(in: store.bundle(for: machine.id)).guestKeyboards == ["de"])
        try await library.refreshSeed(of: machine)
        #expect(await store.rewrittenSeeds[machine.id]?.last?.locale == given)

        let clone = try await library.clone(
            machine, files: nil, snapshot: nil, as: "dev-2", isEphemeral: false, owner: nil)
        #expect(try #require(await store.seeds[clone.id]).locale == nil, "a new instance keeps its guest's")
        #expect(clone.source?.linuxLocale == given)
    }

    // The Mac reads en-VN and VN, which glibc lacks, so English takes its likely region; an agent's machine types US.
    @Test func aLinuxCreationStartsAtTheMacs() async throws {
        let creation = try await library.beginCreation(request(), file: nil)
        #expect(creation.linuxLocale == Self.macLinuxLocale)
        hostLocale.set(Self.berlin)
        var agents = request("agents")
        agents.creator = "claude"
        let agent = try await library.beginCreation(agents, file: nil)
        #expect(agent.linuxLocale?.locale == "de_DE.UTF-8")
        #expect(agent.linuxLocale?.keyboards == ["us"] && agent.linuxLocale?.keyboardSource == .agent)
    }

    @Test func refusesALinuxLocaleGlibcLacks() async throws {
        var request = request()
        request.locale = LocaleChoices(languages: ["en"], region: "VN")
        let error = await #expect(throws: ServiceError.self) { try await library.beginCreation(request, file: nil) }
        #expect(
            error
                == .machineRequestRefused(
                    MachineRequestProblem(
                        .language, .unknownLinuxLocale("en_VN", regions: LinuxLocales.regions(of: "en")))))
        #expect(try await library.creations().isEmpty)
    }

    // Fedora Cloud holds English locales alone, and cloud-init installs no others.
    @Test func aFedoraMachineKeepsItsLocaleForAnotherLanguage() async throws {
        hostLocale.set(Self.berlin)
        let creation = try await library.beginCreation(request(image: "fedora-44"), file: nil)
        #expect(creation.linuxLocale?.locale == nil && creation.linuxLocale?.timeZone == "Europe/Berlin")
        var german = request("de", image: "fedora-44")
        german.locale = LocaleChoices(languages: ["de"])
        let error = await #expect(throws: ServiceError.self) { try await library.beginCreation(german, file: nil) }
        #expect(
            error
                == .machineRequestRefused(
                    MachineRequestProblem(.language, .linuxLanguageNotInImage("de", languages: ["en"]))))
        #expect(try await library.beginCreation(request("deb"), file: nil).linuxLocale?.locale == "de_DE.UTF-8")
    }

    // Omarchy's installer has no cloud-init: its seed carries no locale.
    @Test func anOmarchyMachineHasNoLocale() async throws {
        let (creation, machine, _) = try await stageOmarchy()
        #expect(creation.linuxLocale == nil && machine.source?.linuxLocale == nil)
    }
}
