import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A Linux account's password is hashed when the creation begins and never kept. Its hash waits in the staging bundle
// while the creation runs and goes into the first seed or the answer disc alone: the library keeps no copy, and no seed
// written again carries it (ADR-0215).
extension MachineLibraryTests {
    func linuxRequest(_ name: String = "srv", image: String = "debian-13", password: String?) -> MachineRequest {
        var request = request(name, image: image)
        request.display = MachineTemplate.named(image)?.display
        request.password = password
        return request
    }

    func storedHash(of id: VirtualMachineID) async throws -> String {
        try #require(await store.passwordHashes[id])
    }

    @Test func aLinuxPasswordIsHashedAndKeptNowhere() async throws {
        let creation = try await library.beginCreation(linuxRequest(password: "s3cret pass"), file: nil)

        let hash = try await storedHash(of: creation.id)
        #expect(hash.hasPrefix("$6$rounds=500000$"))
        let salt = String(hash.split(separator: "$")[2])
        #expect(SHA512Crypt.hash("s3cret pass", salt: salt, rounds: LinuxPassword.rounds) == hash)
        #expect(secrets.keys.isEmpty, "no Keychain item")
        #expect(creation.request.password == nil)
        #expect(await store.records[creation.id]?.request.password == nil)
    }

    // Every seed a machine's starts and answers wrote again.
    func rewrittenHashes(of id: VirtualMachineID) async -> [String] {
        (await store.rewrittenSeeds[id] ?? []).compactMap { $0.password?.cryptHash }
    }

    // A server's guest takes the hash at its first boot from the creation's seed, which no start writes again until the
    // guest agent's first answer; that answer writes it without the hash.
    @Test func aServersFirstSeedAloneCarriesTheHash() async throws {
        let creation = try await library.beginCreation(linuxRequest(password: "s3cret"), file: nil)
        let hash = try await storedHash(of: creation.id)
        let machine = try await library.finishLinuxCreation(creation) { _ in }

        #expect(machine.account.hasPassword == true && machine.seedHoldsPassword == true)
        #expect(await store.passwordHashes[machine.id] == nil, "the library keeps no copy")
        let seed = try #require(await store.seeds[machine.id])
        #expect(seed.password == .hash(hash) && seed.adminGroup == "sudo")
        try await library.refreshSeed(of: machine)
        #expect(await store.rewrittenSeeds[machine.id] == nil, "the first start boots the creation's seed")

        #expect(try await library.recordFirstAgentAnswer(of: machine.id))
        let answered = try #require(try await library.machines().first { $0.id == machine.id })
        #expect(answered.seedHoldsPassword == nil && answered.account.hasPassword == true)
        #expect(await store.rewrittenSeeds[machine.id]?.last?.password == .kept, "written again without it")
        try await library.refreshSeed(of: answered)
        try await library.refreshSeed(of: answered)
        #expect(await store.rewrittenSeeds[machine.id]?.count == 3)
        #expect(await rewrittenHashes(of: machine.id).isEmpty)
    }

    @Test func aServerWithoutAPasswordIsSetUpAsBefore() async throws {
        for password in [nil, ""] {
            let creation = try await library.beginCreation(
                linuxRequest("srv\(password == nil ? 1 : 2)", password: password), file: nil)
            #expect(await store.passwordHashes[creation.id] == nil)
            let machine = try await library.finishLinuxCreation(creation) { _ in }
            #expect(machine.account.hasPassword == nil)
            #expect(await store.seeds[machine.id]?.password == nil)
        }
    }

    // The set-up boot gives the guest its password, so the machine joins the library with its seed written again
    // without the hash, and every start writes it so.
    @Test func aDesktopsSetUpSeedAloneCarriesTheHash() async throws {
        let creation = try await library.beginCreation(
            linuxRequest("desk", image: "debian-13-desktop", password: "s3cret"), file: nil)
        let hash = try await storedHash(of: creation.id)
        let (_, machine, _) = try await library.stageLinuxSetUp(creation) { _ in }
        #expect(await store.seeds[machine.id]?.password == .hash(hash))
        #expect(machine.account.hasPassword == true && machine.seedHoldsPassword == nil)

        try await library.commitStaged(machine)

        #expect(await store.passwordHashes[machine.id] == nil)
        #expect(await store.rewrittenSeeds[machine.id]?.last?.password == .kept)
        try await library.refreshSeed(of: machine)
        #expect(await store.rewrittenSeeds[machine.id]?.count == 2)
        #expect(await rewrittenHashes(of: machine.id).isEmpty)
    }

    @Test func aDesktopIsRefusedWithoutAPassword() async throws {
        await #expect(throws: ServiceError.machineRequestRefused(MachineRequestProblem(.password, .passwordRequired))) {
            _ = try await self.library.beginCreation(
                self.linuxRequest("desk", image: "debian-13-desktop", password: nil), file: nil)
        }
        // A creation without a hash, as one begun before desktops took a password, stops at its set-up.
        let creation = MachineCreation(
            request: linuxRequest("desk", image: "debian-13-desktop", password: nil), phase: .download)
        await store.record(creation)
        await #expect(throws: ServiceError.machineRequestRefused(MachineRequestProblem(.password, .passwordRequired))) {
            _ = try await self.library.stageLinuxSetUp(creation) { _ in }
        }
    }

    // Only the answer disc carries the hash; the machine's own seed keeps the password unlocked without it.
    @Test func anInstallersAnswersTakeTheHashAndTheSeedDoesNot() async throws {
        let creation = try await library.beginCreation(
            linuxRequest(image: MachineTemplate.ubuntuServerISOID, password: "s3cret"), file: nil)
        let hash = try await storedHash(of: creation.id)
        let (_, machine, _) = try await library.stageLinuxInstall(creation) { _ in }

        guard case .subiquity(let answers) = try #require(await store.installerAnswers[machine.id]) else {
            Issue.record("Ubuntu's answers")
            return
        }
        #expect(answers.seed.password == .hash(hash) && answers.seed.adminGroup == "sudo")
        #expect(await store.seeds[machine.id]?.password == .kept)
        try await library.commitStaged(machine)
        #expect(await store.passwordHashes[machine.id] == nil)
        try await library.refreshSeed(of: machine)
        #expect(await rewrittenHashes(of: machine.id).isEmpty)
    }

    @Test func omarchysAccountTakesThePersonsHash() async throws {
        let (creation, machine, install) = try await stageOmarchy()
        guard case .omarchy(let answers) = try #require(await store.installerAnswers[machine.id]) else {
            Issue.record("Omarchy's answers")
            return
        }
        let salt = String(answers.userPasswordHash.split(separator: "$")[2])
        #expect(
            SHA512Crypt.hash(Self.desktopPassword, salt: salt, rounds: LinuxPassword.rounds) == answers.userPasswordHash
        )
        #expect(await store.passwordHashes[creation.id] == answers.userPasswordHash)
        #expect(install.signIn?.password != Self.desktopPassword, "root's console password is another")
    }

    // A clone takes the password its source's guest has, and none from a source that never took its own; no clone's
    // seed carries a hash.
    @Test func aCloneKeepsAPasswordTheGuestHas() async throws {
        let creation = try await library.beginCreation(linuxRequest(password: "s3cret"), file: nil)
        let source = try await library.finishLinuxCreation(creation) { _ in }

        let early = try await library.clone(
            source, files: nil, snapshot: nil, as: "early", isEphemeral: false, owner: nil)
        #expect(early.account.hasPassword == nil && early.seedHoldsPassword == nil)
        #expect(await store.seeds[early.id]?.password == nil)
        #expect(await store.passwordHashes[early.id] == nil)

        _ = try await library.recordFirstAgentAnswer(of: source.id)
        let answered = try #require(try await library.machines().first { $0.id == source.id })
        let late = try await library.clone(
            answered, files: nil, snapshot: nil, as: "late", isEphemeral: false, owner: nil)
        #expect(late.account.hasPassword == true && late.seedHoldsPassword == nil)
        #expect(await store.seeds[late.id]?.password == .kept)
    }

    // The template for agents takes none, so a password a request carries is dropped.
    @Test func theTemplateForAgentsTakesNoPassword() async throws {
        let creation = try await library.beginCreation(
            linuxRequest(MachineTemplate.agentLinuxID, image: MachineTemplate.agentLinuxID, password: "s3cret"),
            file: nil)
        #expect(await store.passwordHashes[creation.id] == nil)
        #expect(secrets.keys.isEmpty)
    }
}
