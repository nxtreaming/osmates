import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// A Linux server from a cloud image, a desktop and Linux from an ISO offer the Engine (ADR-0187, ADR-0223).
extension MachineCreatorModelTests {
    @Test func serversAndDesktopsOfferTheEngine() async throws {
        let model = try await makeModel()
        for (id, own, other) in [
            ("debian-13", VirtualMachineEngineKind.virtualization, VirtualMachineEngineKind.hypervisor),
            ("ubuntu-26.04", .virtualization, .hypervisor), ("fedora-44", .virtualization, .hypervisor),
            // On macOS 27 a desktop starts on Apple Virtualization (ADR-0223).
            ("debian-13-desktop", .virtualization, .hypervisor), ("omarchy", .virtualization, .hypervisor),
            ("fedora-44-workstation-iso", .virtualization, .hypervisor), ("linux-iso", .hypervisor, .virtualization),
        ] {
            try choose(id, in: model)
            model.password = "a password"
            model.passwordConfirmation = "a password"
            #expect(model.template?.takesEngineChoice == true, "\(id)")
            #expect(model.template?.engines == [own, other], "\(id)")
            #expect(model.engine == nil && model.request?.engine == nil, "\(id)")
            #expect(model.engineFacts?.engine == own, "\(id)")
            model.engine = other
            #expect(model.engineFacts?.engine == other, "\(id)")
            // Linux from an ISO makes no request until its file is chosen.
            #expect(id == MachineTemplate.linuxISOID || model.request?.engine == other, "\(id)")
            #expect(model.problems(for: .engine).isEmpty, "\(id)")
        }
        for id in [
            "ubuntu-26.04-server-iso", "fedora-44-server-iso", "centos-stream-10-iso", "opensuse-leap-16.0-iso",
            "linux", "macos", "windows",
        ] {
            try choose(id, in: model)
            #expect(model.template?.takesEngineChoice == false, "\(id)")
            #expect(model.engine == nil && model.engineFacts == nil, "a choice starts at the standard engine: \(id)")
            model.engine = .hypervisor
            #expect(model.request.map { $0.engine == nil } != false, "\(id)")
        }
    }

    // Memory snapshots and 3D acceleration are on both engines, so the footnote leaves them out.
    @Test func theFootnoteSaysWhatTheEngineChanges() async throws {
        let model = try await makeModel()
        try choose("debian-13", in: model)
        #expect(model.engineFacts?.has == [.rosetta, .secureBoot])
        #expect(model.engineFacts?.lacks == [.battery, .fiveMouseButtons, .sound, .camera, .securityKey])
        #expect(model.engineTemplate?.takesSecureBoot == true)

        model.engine = .hypervisor
        #expect(model.engineFacts?.engine == .hypervisor)
        #expect(model.engineFacts?.has == [.battery, .fiveMouseButtons, .sound, .camera, .securityKey])
        #expect(model.engineFacts?.lacks == [.rosetta, .secureBoot])
        #expect(model.engineTemplate?.takesSecureBoot == false, "the form hides Secure Boot")
        model.secureBoot = true
        #expect(model.request?.secureBoot == nil && model.problems(for: .secureBoot).isEmpty)

        try choose("ubuntu-26.04", in: model)
        #expect(model.engine == nil && model.engineFacts?.engine == .virtualization, "another choice starts over")
    }

    @Test func createsTheServerOnTheChosenEngine() async throws {
        let model = try await makeModel()
        try choose("fedora-44", in: model)
        model.name = "engine"
        model.engine = .hypervisor
        try await eventually(timeout: .seconds(3)) { model.canCreate }

        let job = try #require(await model.create())

        #expect(job.kind == .createMachine && job.machine == "engine")
        try await eventually(timeout: .seconds(3)) {
            await store.configurations.values.contains { $0.name == "engine" }
        }
        let machine = try #require(await store.configurations.values.first { $0.name == "engine" })
        #expect(machine.chosenEngine == .hypervisor && machine.engine == .hypervisor)
        #expect(machine.secureBoot == nil && machine.sound != nil)
    }
}
