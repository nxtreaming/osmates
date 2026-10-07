import Foundation
import OSMatesDomain
import OSMatesImages
import Testing

// OSMates' own engine on Hypervisor.framework (ADR-0018) boots EDK2 from Debian's archive to the UEFI shell.
extension IntegrationTests {
    @Suite struct HypervisorEngine {
        let environment = IntegrationEnvironment.current

        @Test(.timeLimit(.minutes(10)))
        func bootsUEFIFirmwareToItsShell() async throws {
            let environment = try #require(environment)
            let firmware = try await ImageCache().firmware(.edk2)
            let work = environment.workDirectory.appending(
                path: "uefi-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: work) }
            let variables = work.appending(path: "variables.fd")
            try FileManager.default.copyItem(at: firmware.variables, to: variables)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: variables.path)
            let spec = VirtualMachineSpec(
                name: "uefi-shell", cpuCount: 2, memorySize: 1 << 30,
                boot: .firmware(FirmwareBoot(code: firmware.code, variables: variables)),
                serialConsoleLog: work.appending(path: "serial.log"))
            let specFile = work.appending(path: "spec.json")
            try JSONEncoder().encode(spec).write(to: specFile)
            defer { environment.stop(spec) }

            try environment.run(environment.cli, "vm", "start", specFile.path)

            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    environment.console(of: spec).contains("Shell>")
                }, "\(environment.console(of: spec).suffix(2000))")
            #expect(environment.console(of: spec).contains("UEFI firmware (version \(firmware.version)"))
            try environment.run(environment.cli, "vm", "stop", spec.id.description)
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try environment.status(of: spec)?.state == .stopped
                })
        }
    }
}
