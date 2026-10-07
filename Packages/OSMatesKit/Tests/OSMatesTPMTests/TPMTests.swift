import Foundation
import Testing

@testable import OSMatesTPM

// One test, as libtpms runs one TPM in a process.
@Suite struct TPMTests {
    @Test func startsAnswersAndKeepsItsState() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "osmates-tpm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let tpm = try TPM(state: directory)
        #expect(tpm.bufferSize == 4096)
        #expect(throws: TPMError.alreadyRunning) { try TPM(state: directory) }

        // TPM2_Startup(TPM_SU_CLEAR), then TPM2_GetRandom for 8 bytes.
        let startup = tpm.execute(Data([0x80, 0x01, 0, 0, 0, 12, 0, 0, 0x01, 0x44, 0, 0]), locality: 0)
        #expect(startup == Data([0x80, 0x01, 0, 0, 0, 10, 0, 0, 0, 0]))
        let random = tpm.execute(Data([0x80, 0x01, 0, 0, 0, 12, 0, 0, 0x01, 0x7B, 0, 8]), locality: 0)
        #expect(random.count == 20)
        #expect(random.prefix(12) == Data([0x80, 0x01, 0, 0, 0, 20, 0, 0, 0, 0, 0, 8]))

        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "tpm2-00.permall").path))
    }
}
