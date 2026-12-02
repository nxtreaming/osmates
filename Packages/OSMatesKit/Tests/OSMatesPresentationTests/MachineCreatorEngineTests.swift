import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// Only a Linux server from a cloud image offers the Engine (ADR-0187).
extension MachineCreatorModelTests {
    @Test func onlyALinuxServerOffersTheEngine() async throws {
        let model = try await makeModel()
        for id in ["debian-13", "ubuntu-26.04", "fedora-44"] {
            try choose(id, in: model)
            #expect(model.template?.takesEngineChoice == true, "\(id)")
            #expect(model.engine == nil && model.request?.engine == nil, "\(id)")
            #expect(model.engineFacts?.engine == .virtualization, "\(id)")
            model.engine = .hypervisor
            #expect(model.request?.engine == .hypervisor, "\(id)")
            #expect(model.problems(for: .engine).isEmpty, "\(id)")
        }
        for id in [
            "debian-13-desktop", "omarchy", "ubuntu-26.04-server-iso", "fedora-44-server-iso",
            "fedora-44-workstation-iso", "centos-stream-10-iso", "opensuse-leap-16.0-iso", "linux", "linux-iso",
            "macos", "windows",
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
