import Foundation
import Testing

@testable import OSMatesDomain

// A machine on the engine has a security key only once the person turns it on, from its next start; its passkeys are
// a file of its bundle that nothing copies (ADR-0199).
@Suite struct SecurityKeySettingTests {
    typealias Machines = MachineSettingChangeTests

    @Test func turnsOnWhileStoppedOnTheEngineAlone() throws {
        var machine = Machines.machine(.windows)
        var spec = Machines.spec(of: machine)
        let before = spec
        let on = MachineSettingChange.securityKey(true)
        #expect(spec.securityKey == nil, "off until the person turns it on")

        try on.validate(for: spec)
        on.apply(to: &machine)
        on.apply(to: &spec)

        #expect(on.timing == .whileStopped)
        #expect(machine.securityKey == true && spec == before, "a running machine's spec never takes it")
        let bundle = MachineBundle(url: URL(filePath: "/tmp/x.osmate"))
        #expect(machine.spec(in: bundle).securityKey == bundle.securityKey)
        #expect(machine.spec(in: bundle).engineFacts.has.contains(.securityKey))
        #expect(on.description == "security key on")
        #expect(AuditDetail.settingChange(on) == ["securityKey": true])
        #expect(on.editionUse == nil, "every edition has it")
        let off = MachineSettingChange.securityKey(false)
        off.apply(to: &machine)
        #expect(machine.securityKey == nil, "off is absent")
        #expect(machine.spec(in: bundle).securityKey == nil)

        var linux = Machines.machine(.linux)
        linux.chosenEngine = .hypervisor
        try on.validate(for: Machines.spec(of: linux))
        for system in [GuestOperatingSystem.linux, .macOS] {
            #expect(throws: SecurityKeyError.notOnThisMachine) {
                try on.validate(for: Machines.spec(of: Machines.machine(system)))
            }
        }
        var framework = Machines.machine(.linux)
        framework.securityKey = true
        #expect(framework.spec(in: bundle).securityKey == nil)
        var file = Machines.spec(of: Machines.machine(.linux))
        file.securityKey = bundle.securityKey
        #expect(throws: VirtualMachineSpecError.invalidSecurityKey(.notOnThisMachine)) { try file.validate() }
    }

    // The sheet's site and account names: short, and without what would show other text than the guest sent.
    @Test func showsTheGuestsWordsAsPlainText() {
        #expect(SecurityKey.shown("webauthn.io") == "webauthn.io")
        #expect(SecurityKey.shown("evil\u{202E}oi.nhtuabew") == "eviloi.nhtuabew")
        #expect(SecurityKey.shown("a\nb\u{0000}c") == "abc")
        let long = SecurityKey.shown(String(repeating: "x", count: 200))
        #expect(long.count == SecurityKey.shownLength && long.hasSuffix("…"))
    }

    @Test func tellsHowToStartWithoutAKeyThatDoesNotOpen() {
        let error = SecurityKeyError.notOpened(machine: "win11", reason: "this Mac's Secure Enclave doesn't open them.")
        #expect(error.description.hasPrefix("The security key of win11 didn't start: this Mac's Secure Enclave"))
        #expect(error.description.hasSuffix("Turning the key off, which erases its passkeys, lets the machine start."))
    }
}
