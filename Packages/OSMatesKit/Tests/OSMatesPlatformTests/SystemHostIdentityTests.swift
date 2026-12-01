import Foundation
import OSMatesProcess
import OSMatesTesting
import Testing

@testable import OSMatesPlatform

@Suite(.timeLimit(.minutes(1))) struct SystemHostIdentityTests {
    // Worked out with Python's hmac module by RFC 5869's two steps, apart from CryptoKit.
    @Test func derivesTheIDByHKDF() throws {
        let sample = try #require(UUID(uuidString: "00112233-4455-6677-8899-aabbccddeeff"))
        #expect(
            SystemHostIdentity.machineID(of: sample)
                == "6dd629f38e8b45fdec1b354eb6576b227261c33b7e8f38c62cabbdd59a3f87d6")
        #expect(
            SystemHostIdentity.machineID(of: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)))
                == "4a824205e22e417d6c09791d7566f893a88b6101eb9337d7997098f27e740e5c")
        #expect(SystemHostIdentity.machineID(of: sample) == FakeHostIdentity.sampleID)
    }

    // ioreg(8) prints the same registry property. Checks on this Mac's values take a Bool, so no failure message
    // carries the hardware UUID, the derived ID or the computer name.
    @Test func derivesFromThisMacsHardwareUUID() async throws {
        let ran = try await ChildProcess.run(
            URL(filePath: "/usr/sbin/ioreg"), ["-rd1", "-c", "IOPlatformExpertDevice"], within: .seconds(20))
        let printed = String(decoding: ran.output, as: UTF8.self)
            .firstMatch(of: /"IOPlatformUUID" = "([0-9A-Fa-f-]{36})"/)
            .flatMap { UUID(uuidString: String($0.1)) }
        let uuid = try #require(printed)
        let expected = SystemHostIdentity.machineID(of: uuid)
        let machineID = try SystemHostIdentity().machineID
        let matches = machineID == expected
        #expect(matches)
        let isHex = machineID.wholeMatch(of: /[0-9a-f]{64}/) != nil
        #expect(isHex)
        let showsTheUUID = machineID.contains(uuid.uuidString.lowercased().filter { $0 != "-" })
        #expect(!showsTheUUID)
    }

    @Test func staysTheSameAcrossReads() throws {
        let first = try SystemHostIdentity().machineID
        for _ in 0..<5 {
            let same = try SystemHostIdentity().machineID == first
            #expect(same)
        }
    }

    @Test func namesThisMacAsSharingSettingsDo() async throws {
        let ran = try await ChildProcess.run(
            URL(filePath: "/usr/sbin/scutil"), ["--get", "ComputerName"], within: .seconds(20))
        let name = String(decoding: ran.output, as: UTF8.self).trimmingCharacters(in: .newlines)
        let sameName = SystemHostIdentity().computerName == (ran.status == 0 && !name.isEmpty ? name : nil)
        #expect(sameName)
    }

    @Test func fakeRenamesAndFails() throws {
        let fake = FakeHostIdentity()
        #expect(try fake.machineID == FakeHostIdentity.sampleID && fake.computerName == "Build Mac")
        fake.rename(to: nil)
        #expect(fake.computerName == nil)
        fake.fail(with: HostIdentityError.noHardwareUUID)
        #expect(throws: HostIdentityError.self) { try fake.machineID }
        fake.fail(with: nil)
        #expect(try fake.machineID == FakeHostIdentity.sampleID)
    }
}
