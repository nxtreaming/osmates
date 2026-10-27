import Foundation
import OSMatesDomain
import Testing

// An engine machine's processor, fixed when it is made (ADR-0096).
@Suite struct ProcessorModelTests {
    // What Windows on the engine showed before ADR-0096: a change of the standard is a deliberate edit here.
    @Test func standardIsWhatMachinesShowToday() throws {
        let standard = ProcessorModel.standard
        #expect(standard.manufacturer == "OSMates")
        #expect(standard.name == "OSMates Virtual CPU")
        #expect(standard.clockSpeed == 3072)
        #expect(standard.midr == 0x610F_0000)
        try standard.validate()
    }

    @Test func standardFollowsTheEngine() {
        #expect(ProcessorModel.standard(for: .hypervisor) == .standard)
        #expect(ProcessorModel.standard(for: .virtualization) == nil)
    }

    @Test(arguments: [
        "", String(repeating: "x", count: 65), " lead", "trail ", "tab\t", "line\nbreak", "Ünïcode", "nul\u{0}",
        "x\u{7F}",
    ])
    func refusesNamesSMBIOSMisreads(text: String) {
        var named = ProcessorModel.standard
        named.name = text
        #expect(throws: ProcessorModelError.invalidName(text)) { try named.validate() }
        var made = ProcessorModel.standard
        made.manufacturer = text
        #expect(throws: ProcessorModelError.invalidManufacturer(text)) { try made.validate() }
    }

    // Every printable character from 0x21 to 0x7E, between the two.
    @Test func takesSixtyFourPrintableCharacters() throws {
        let printable = (0x20...0x7E).map { Character(Unicode.Scalar(UInt8($0))) }
        var processor = ProcessorModel.standard
        processor.name = "A" + String(printable.dropFirst().prefix(62)) + "~"
        processor.manufacturer = String(printable.dropFirst(63)) + String(repeating: "M", count: 32)
        #expect(processor.name.count == 64 && processor.manufacturer.count == 64)
        try processor.validate()
    }

    @Test func refusesAnUnknownSpeed() throws {
        var processor = ProcessorModel.standard
        processor.clockSpeed = 0
        #expect(throws: ProcessorModelError.unknownClockSpeed) { try processor.validate() }
        for speed: UInt16 in [1, 65535] {
            processor.clockSpeed = speed
            try processor.validate()
        }
    }

    // MIDR_EL1's architecture field, bits 19 to 16, is 0xF on Armv8 and later.
    @Test func refusesAMIDRThatIsNotArmv8() throws {
        var processor = ProcessorModel.standard
        for midr: UInt32 in [0x6100_0000, 0x6101_0000, 0x6108_0000, 0x610E_0000] {
            processor.midr = midr
            #expect(throws: ProcessorModelError.invalidMIDR(midr)) { try processor.validate() }
        }
        processor.midr = 0x610F_0001
        try processor.validate()
    }

    @Test func codesAsConfigJSONHasIt() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(ProcessorModel.standard)
        #expect(
            String(decoding: data, as: UTF8.self)
                == #"{"clockSpeed":3072,"manufacturer":"OSMates","midr":1628372992,"name":"OSMates Virtual CPU"}"#)
        #expect(try JSONDecoder().decode(ProcessorModel.self, from: data) == .standard)
    }

    // Each refusal states the rule, which `vm set` prints alone.
    @Test func describesEachRefusal() {
        #expect(
            ProcessorModelError.notOnThisEngine.description
                == "Virtualization.framework sets its guests' processor; only machines on OSMates' engine have a "
                + "processor to name.")
        #expect(
            ProcessorModelError.invalidName("").description
                == "\"\" cannot name a processor: use 1 to 64 printable ASCII characters, without a space at either "
                + "end.")
        #expect(
            ProcessorModelError.invalidManufacturer("a\nb").description
                == #""a\nb" cannot be a processor's maker: use 1 to 64 printable ASCII characters, without a space at "#
                + "either end.")
        #expect(
            ProcessorModelError.unknownClockSpeed.description
                == "A processor's speed is 1 to 65535 MHz: SMBIOS reads 0 as unknown.")
        #expect(
            ProcessorModelError.invalidMIDR(0x6100_0000).description
                == "0x61000000 is not an Armv8 MIDR_EL1: its bits 19 to 16 are 0xF.")
    }
}
