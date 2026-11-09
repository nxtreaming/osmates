import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// An Omarchy machine stages its empty disk beside the cached ISO and its answer disc, and boots once to install with
// the console sign-in that runs OSMates' set-up (ADR-0156).
extension MachineLibraryTests {
    func stageOmarchy(name: String = "arch") async throws
        -> (MachineCreation, MachineConfiguration, VirtualMachineSpec)
    {
        var request = request(name, image: "omarchy")
        request.memorySize = 8 << 30
        request.diskSize = 64 << 30
        request.display = DisplaySpec(width: 1920, height: 1080)
        let creation = try await library.beginCreation(request, file: nil)
        return try await library.stageLinuxInstall(creation) { _ in }
    }

    @Test func anOmarchyMachineInstallsFromTheCachedISO() async throws {
        let (creation, machine, install) = try await stageOmarchy()
        let bundle = store.stagingBundle(for: machine.id)

        #expect(await images.requests == ["omarchy"])
        #expect(await store.installerMedia[machine.id] == URL(filePath: "/fake/Images/omarchy.img"))
        #expect(machine.source?.image == "omarchy")
        #expect(machine.display == DisplaySpec(width: 1920, height: 1080) && machine.diskSize == 64 << 30)
        #expect(creation.phase == .install)
        #expect(await store.records[creation.id]?.phase == .install)
        #expect(await store.staged[machine.id] == machine)
        #expect(await store.configurations[machine.id] == nil)
        #expect(install.disks.map(\.image) == [bundle.rootDisk], "the installer writes /dev/vda")
        #expect(
            install.discDrives == [
                DiscDrive(disc: bundle.installationMedia, isRequired: true),
                DiscDrive(disc: bundle.answerFile, isRequired: true),
            ])
        #expect(install.network != nil && install.suspension == nil && install.display == machine.display)
        #expect(install.serialConsoleLog == bundle.serialLog)
        #expect(throws: Never.self) { try install.validate() }
        // A library start has the seed, as every Linux machine of an image does.
        #expect(machine.spec(in: bundle).disks.map(\.image) == [bundle.rootDisk, bundle.seed])
    }

    @Test func theAnswersNameTheMachineAndItsAccount() async throws {
        let (_, machine, install) = try await stageOmarchy()
        let answers = try #require(await store.installerAnswers[machine.id])

        #expect(answers.hostname == "arch" && answers.user == "dat" && answers.diskSize == 64 << 30)
        #expect(answers.authorizedKeys == ["ssh-ed25519 AAAA dat@mac"])
        #expect(answers.rootPasswordHash.hasPrefix("$6$") && answers.userPasswordHash.hasPrefix("$6$"))
        #expect(answers.rootPasswordHash != answers.userPasswordHash)
        let signIn = try #require(install.consoleSignIn)
        #expect(signIn.prompt == "arch login:" && signIn.user == "root")
        #expect(signIn.command == InstallerAnswers.setUpCommand)
        let salt = String(answers.rootPasswordHash.split(separator: "$")[1])
        #expect(SHA512Crypt.hash(signIn.password, salt: salt) == answers.rootPasswordHash, "the console's password")
        #expect(await store.seeds[machine.id]?.desktop == nil, "Omarchy has no cloud-init desktop")
    }

    @Test func eachStagingSignsInWithANewPassword() async throws {
        let (_, _, first) = try await stageOmarchy(name: "one")
        let (_, _, second) = try await stageOmarchy(name: "two")
        #expect(first.consoleSignIn?.password != second.consoleSignIn?.password)
    }

    @Test func aCloudImageTemplateIsNotStagedAsAnInstaller() async throws {
        let creation = try await library.beginCreation(request("dev"), file: nil)
        await #expect(throws: ServiceError.self) { try await library.stageLinuxInstall(creation) { _ in } }
    }

    // The ISO's download, then the cached ISO and the installed system's disk (ADR-0156).
    @Test func anOmarchyEstimateCountsTheISOAndTheInstall() async throws {
        let estimate = try await library.estimate(template: "omarchy", diskSize: 64 << 30, file: nil)
        let template = try #require(MachineTemplate.named("omarchy"))
        #expect(estimate.download == template.downloadSize)
        #expect(estimate.system == template.installedSize + template.unpackedSize)
        await images.cache("omarchy")
        let cached = try await library.estimate(template: "omarchy", diskSize: 64 << 30, file: nil)
        #expect(cached.download == 0 && cached.system == template.installedSize)
    }

    @Test func anOmarchyRequestTakesNoUserData() async throws {
        var request = request("arch", image: "omarchy")
        request.memorySize = 8 << 30
        request.diskSize = 64 << 30
        request.userData = try GuestUserData(Data("#cloud-config\nruncmd: [true]\n".utf8))
        await #expect(throws: ServiceError.self) { try await library.beginCreation(request, file: nil) }
    }
}
