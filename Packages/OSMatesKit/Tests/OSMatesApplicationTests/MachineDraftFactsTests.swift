import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// What the setup assistant's tools answer the model: the creator's images, this Mac's limits and its edition
// (ADR-0201).
struct MachineDraftFactsTests {
    let facts = MachineDraftFacts(templates: MachineTemplate.catalog(), host: .fake, entitlement: .free(.account))

    @Test func imagesAreTheCreatorsOwn() {
        #expect(facts.templates.map(\.id).contains("debian-13"))
        #expect(!facts.templates.contains { $0.id == MachineTemplate.agentLinuxID })
        #expect(!facts.templates.contains { $0.id == MachineTemplate.macOSXcodeID })
        #expect(!facts.templates.contains { $0.source == .otherApp })

        let all = facts.images(for: nil).split(separator: "\n")
        #expect(all.count == facts.templates.count)
        #expect(
            facts.images(for: .windows)
                == "windows: Windows 11 for Arm. Windows, installed from Microsoft's ISO the person chooses."
                + " Engines: hypervisor. Default 4 CPUs, 8 GiB memory, 64 GiB disk.")
        let linux = facts.images(for: .linux)
        #expect(
            linux.contains(
                "debian-13: Debian 13 (trixie). Linux server reached over SSH, no display. Engines: virtualization,"
                    + " hypervisor. Default 4 CPUs, 4 GiB memory, 32 GiB disk."))
        #expect(linux.contains("debian-13-desktop: Debian 13 Desktop. Linux desktop, Xfce, signs in by itself."))
        #expect(linux.contains("3D on."))
        #expect(!linux.contains("windows") && !linux.contains("macos:"))
        #expect(facts.images(for: .macOS).hasPrefix("macos: macOS. macOS, Apple's newest for this Mac."))
    }

    @Test func limitsAreThisMacsForTheImage() {
        #expect(
            facts.limits(image: "debian-13", engine: nil)
                == "debian-13 on virtualization: CPUs 1 to 10. Memory 512 MiB to 28 GiB; this Mac has 32 GiB and keeps"
                + " 4 GiB for itself. Disk 4 GiB to 2048 GiB. 3D: no.")
        #expect(facts.limits(image: "debian-13", engine: .hypervisor).hasPrefix("debian-13 on hypervisor:"))
        #expect(facts.limits(image: "debian-13-desktop", engine: nil).hasSuffix("3D: yes."))
        #expect(facts.limits(image: "debian-13-desktop", engine: nil).hasPrefix("debian-13-desktop on hypervisor:"))
        #expect(
            facts.limits(image: MachineTemplate.ubuntuServerISOID, engine: .hypervisor).hasPrefix(
                "\(MachineTemplate.ubuntuServerISOID) runs on virtualization only."))
        #expect(facts.limits(image: "windows", engine: nil).contains("CPUs 2 to 10. Memory 4 GiB to 32 GiB;"))
        #expect(facts.limits(image: "kali", engine: nil) == "No image kali. Call images for the ids.")
        #expect(facts.limits(image: MachineTemplate.agentLinuxID, engine: nil).hasPrefix("No image"))
    }

    @Test func theEditionSaysHowManyMachinesRunAtOnce() {
        #expect(facts.edition().hasPrefix("This Mac runs OSMates Free: 2 machines at once."))
        let pro = MachineDraftFacts(templates: [], host: .fake, entitlement: .beta)
        #expect(pro.edition().hasPrefix("This Mac runs OSMates Pro: any number of machines at once."))
        let unknown = MachineDraftFacts(templates: [], host: .fake, entitlement: nil)
        #expect(unknown.edition().hasPrefix("This Mac's edition isn't known yet."))
        #expect(unknown.images(for: .linux) == "No image of that system.")
    }
}
