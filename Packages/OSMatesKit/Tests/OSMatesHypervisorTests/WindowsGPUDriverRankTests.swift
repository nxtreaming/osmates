import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesHypervisor

// ADR-0057, amendment of 2026-11-14: Windows ranks each driver an INF offers a device by Microsoft's identifier score
// over the IDs its PCI bus driver reports, so with viogpudo and viogpu3d both installed the 2D GPU keeps viogpudo and
// the accelerated GPU takes viogpu3d.
@Suite(.timeLimit(.minutes(1))) struct WindowsGPUDriverRankTests {
    // viogpu3d.inx's model lines in OSMates' fork of kvm-guest-drivers-windows: QEMU's virtio-gpu-gl-pci, then
    // OSMates' accelerated GPU, each a hardware ID alone.
    static let viogpu3d = [
        ["PCI\\VEN_1AF4&DEV_1050&SUBSYS_11001AF4&REV_01"],
        ["PCI\\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_02"],
    ]

    // The IDs Windows 11's PCI bus driver reports, most specific first ("Identifiers for PCI Devices"): since Windows
    // 10 the revision's and the bare device's forms are compatible IDs only, which NetKVM's observed rank of 00FF3001
    // on the engine shows (ADR-0057).
    struct WindowsIDs {
        var hardware: [String]
        var compatible: [String]

        init(_ function: PCIFunction) {
            func hex(_ value: UInt64, _ digits: Int) -> String {
                let text = String(value, radix: 16, uppercase: true)
                return String(repeating: "0", count: max(digits - text.count, 0)) + text
            }
            let ids = function.readConfiguration(at: 0x00, width: 4)
            let subsystem = function.readConfiguration(at: 0x2C, width: 4)
            let classAndRevision = function.readConfiguration(at: 0x08, width: 4)
            let vendor = "PCI\\VEN_" + hex(ids & 0xFFFF, 4)
            let device = vendor + "&DEV_" + hex(ids >> 16, 4)
            let subsys = "&SUBSYS_" + hex(subsystem >> 16, 4) + hex(subsystem & 0xFFFF, 4)
            let revision = "&REV_" + hex(classAndRevision & 0xFF, 2)
            let classCode = hex(classAndRevision >> 8, 6)
            let subclass = String(classCode.prefix(4))
            hardware = [
                device + subsys + revision, device + subsys, device + "&CC_" + classCode, device + "&CC_" + subclass,
            ]
            compatible = [
                device + revision, device, vendor + "&CC_" + classCode, vendor + "&CC_" + subclass, vendor,
                "PCI\\CC_" + classCode, "PCI\\CC_" + subclass,
            ]
        }

        // Microsoft's identifier score of an INF model line, its hardware ID then its compatible IDs ("Identifier
        // Score"): nil when no ID of the line is one of the device's. Windows compares IDs without case.
        func score(of line: [String]) -> Int? {
            let line = line.map { $0.uppercased() }
            guard let infHardware = line.first else { return nil }
            let infCompatible = Array(line.dropFirst())
            var scores: [Int] = []
            for (index, id) in hardware.map({ $0.uppercased() }).enumerated() {
                if id == infHardware { scores.append(index) }
                if infCompatible.contains(id) { scores.append(0x1000 + index) }
            }
            for (index, id) in compatible.map({ $0.uppercased() }).enumerated() {
                if id == infHardware { scores.append(0x2000 + index) }
                if let position = infCompatible.firstIndex(of: id) { scores.append(0x3000 + index + position * 0x100) }
            }
            return scores.min()
        }

        func score(of lines: [[String]]) -> Int? {
            lines.compactMap(score(of:)).min()
        }
    }

    // viogpudo 0.1.302's model lines, as ThirdParty/virtio-win carries its INF.
    static func viogpudo() throws -> [[String]] {
        let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(
            contentsOf: repository.appending(path: "ThirdParty/virtio-win/viogpudo/viogpudo.inf"), encoding: .utf8)
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(separator: "=", maxSplits: 1).last?.split(separator: ",") ?? []
            let ids = fields.dropFirst().map { $0.trimmingCharacters(in: .whitespaces) }
            return ids.first?.hasPrefix("PCI\\VEN_1AF4&DEV_1050") == true ? ids : nil
        }
    }

    @Test func eachGPUBindsItsOwnDriver() throws {
        let viogpudo = try Self.viogpudo()
        #expect(viogpudo == [["PCI\\VEN_1AF4&DEV_1050&SUBSYS_11001AF4&REV_01", "PCI\\VEN_1AF4&DEV_1050"]])

        let driver = VirtioDriver()
        let twoD = WindowsIDs(
            VirtioGPU(
                memory: driver.memory, width: 2880, height: 1800, scale: 2, system: .windows, interruptLine: { _ in },
                sendMessage: { _, _ in }))
        #expect(twoD.hardware.first == "PCI\\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_01")
        #expect(twoD.score(of: viogpudo) == 0x3001, "the bare device, as NetKVM's 00FF3001")
        #expect(twoD.score(of: Self.viogpu3d) == nil, "viogpu3d never takes the 2D GPU")

        let harness = try AcceleratedGPUHarness(system: .windows)
        defer { harness.device.stop() }
        let accelerated = WindowsIDs(harness.device)
        #expect(accelerated.hardware.first == "PCI\\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_02")
        #expect(accelerated.score(of: Self.viogpu3d) == 0, "its own hardware ID, the best match there is")
        #expect(accelerated.score(of: viogpudo) == 0x3001, "viogpudo stays the way back without viogpu3d")
        #expect(twoD.hardware != accelerated.hardware, "two device instances, each with its driver")
    }

    // The four kinds of match, and the positions that rank each, as Microsoft's page counts them.
    @Test func scoresAsMicrosoftDescribes() {
        let driver = VirtioDriver()
        let ids = WindowsIDs(
            VirtioGPU(
                memory: driver.memory, width: 1280, height: 800, interruptLine: { _ in }, sendMessage: { _, _ in }))
        let full = "PCI\\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_01"
        #expect(ids.score(of: [full]) == 0x0000)
        #expect(ids.score(of: ["PCI\\VEN_1AF4&DEV_1050&SUBSYS_11011AF4"]) == 0x0001)
        #expect(ids.score(of: ["PCI\\VEN_FFFF&DEV_0000", full]) == 0x1000)
        #expect(ids.score(of: ["pci\\ven_1af4&dev_1050"]) == 0x2001, "without case")
        #expect(ids.score(of: ["PCI\\VEN_FFFF&DEV_0000", "PCI\\VEN_FFFF&DEV_0001", "PCI\\CC_0380"]) == 0x3106)
        #expect(ids.score(of: ["PCI\\VEN_FFFF&DEV_0000"]) == nil)
    }
}
