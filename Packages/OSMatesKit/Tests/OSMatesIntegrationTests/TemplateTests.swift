import CryptoKit
import Foundation
import OSMatesDomain
import Testing

// ADR-0161: a machine made from a template boots and writes on either engine, and the template's disk keeps its
// SHA-256. The Linux check makes a Debian machine of the library's image on Virtualization.framework; the Windows check
// makes a clone of the Windows suite's base the template, so the base itself is only cloned. One guest at a time.
enum TemplateSettings {
    static let windowsBase = IntegrationEnvironment.setting("OSMATES_WINDOWS_BASE")
}

extension IntegrationTests {
    @Suite(.serialized) struct Templates {
        let environment = IntegrationEnvironment.current

        static func decoded<Value: Decodable>(_ json: String, as type: Value.Type) throws -> Value {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(type, from: Data(json.utf8))
        }

        static func decoded(_ json: String) throws -> MachineConfiguration {
            try decoded(json, as: MachineConfiguration.self)
        }

        static func sha256(of file: URL) throws -> String {
            try IntegrationTests.Windows.digest(of: file).map { String(format: "%02x", $0) }.joined()
        }

        // What nothing may change: the root disk and the firmware's variables, and on the engine the TPM's state and
        // the clock.
        static func digests(of bundle: MachineBundle) throws -> [String: String] {
            var files = [bundle.rootDisk, bundle.variableStore, bundle.realTimeClock]
            let tpm =
                (try? FileManager.default.contentsOfDirectory(at: bundle.tpmState, includingPropertiesForKeys: nil))
            files += (tpm ?? []).sorted { $0.path < $1.path }
            var digests: [String: String] = [:]
            for file in files where FileManager.default.fileExists(atPath: file.path) {
                digests[file.lastPathComponent] = try sha256(of: file)
            }
            return digests
        }

        func name(_ kind: String) -> String {
            "it-\(kind)-\(UUID().uuidString.prefix(8).lowercased())"
        }

        // One guest at a time: nothing else runs when a machine of the test starts.
        func startsAlone(_ name: String, in environment: IntegrationEnvironment) throws {
            let running = try environment.virtualMachines().filter { $0.state != .stopped && $0.name != name }
            try #require(running.isEmpty, "\(running.map(\.name)) run, and the suite runs one guest at a time")
            let started = try IntegrationEnvironment.finished(
                environment.cli, ["vm", "start", name, "--no-window", "--wait", "agent"], timeout: .seconds(1200))
            try #require(started.worked, "\(started.errors)")
        }

        // The machine made from `template`, its writes read back after a cold start, and the template as it was. Returns
        // what `read` printed.
        @discardableResult
        func makesAMachine(
            from template: MachineConfiguration, write: [String], read: [String],
            in environment: IntegrationEnvironment
        ) async throws -> String {
            let bundle = MachineBundle(library: IntegrationTests.CloudImages.library, id: template.id)
            let before = try Self.digests(of: bundle)
            try #require(before["disk.img"] != nil, "\(bundle.rootDisk.path) is missing")

            let refusal = environment.failure(["vm", "start", template.name, "--no-window"])
            #expect(
                refusal?.contains("is a template, which never starts or changes") == true, "\(refusal ?? "it started")")
            #expect(environment.failure(["vm", "set", template.name, "--cpus", "2"])?.contains("template") == true)
            #expect(environment.failure(["snapshot", "create", template.name])?.contains("template") == true)

            let made = name("from-template")
            defer { environment.remove(made) }
            let machine = try Self.decoded(
                try environment.run(environment.cli, "vm", "clone", template.name, made, "--json"))
            #expect(machine.origin?.machine == template.id && machine.origin?.templateSince == template.templateSince)
            #expect(!machine.isTemplate)

            try startsAlone(made, in: environment)
            let written = try environment.guestOutput(made, write).trimmingCharacters(in: .whitespacesAndNewlines)
            try await environment.stopsAndWaits(made)
            try startsAlone(made, in: environment)
            let readBack = try environment.guestOutput(made, read).trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(!written.isEmpty && readBack.lowercased().contains(written.lowercased()), "\(written) \(readBack)")
            try await environment.stopsAndWaits(made)

            let after = try Self.digests(of: bundle)
            #expect(after == before, "the template's files changed: \(before) \(after)")
            print(
                "Template \(template.name): disk.img SHA-256 \(before["disk.img"] ?? "") before and after \(made) ran.")

            let listed = try Self.decoded(
                try environment.run(environment.cli, "template", "list", "--json"), as: [TemplateMachine].self)
            #expect(
                listed.first { $0.id == template.id }?.machines
                    == [TemplateMachine.Made(id: machine.id, name: made, current: true)])
            return readBack
        }

        // A library Debian machine, booted once so that its first boot's work is in the template.
        @Test(.timeLimit(.minutes(60)))
        func makesALinuxMachineFromATemplateOnVirtualization() async throws {
            let environment = try #require(environment)
            let source = name("template")
            defer { environment.remove(source) }
            _ = try environment.run(
                environment.cli, "vm", "create", source, "--image", "debian-13", "--memory", "2G", "--disk", "8G",
                "--json", timeout: .seconds(2700))
            try startsAlone(source, in: environment)
            let marker = try environment.guestOutput(
                source, "sh", "-c",
                "head -c 1048576 /dev/urandom > /var/tmp/marker && sync && sha256sum < /var/tmp/marker")
            try await environment.stopsAndWaits(source)

            let template = try Self.decoded(try environment.run(environment.cli, "template", "make", source, "--json"))
            #expect(template.isTemplate)

            let readBack = try await makesAMachine(
                from: template,
                write: [
                    "sh", "-c",
                    "head -c 67108864 /dev/urandom > /var/tmp/written && sync && sha256sum < /var/tmp/written | cut -d' ' -f1",
                ],
                read: ["sh", "-c", "sha256sum < /var/tmp/written | cut -d' ' -f1 && sha256sum < /var/tmp/marker"],
                in: environment)
            let markerDigest = String(marker.prefix { !$0.isWhitespace })
            #expect(!markerDigest.isEmpty && readBack.contains(markerDigest), "the template's file: \(readBack)")
        }

        // A clone of the Windows base, never started, as the template.
        @Test(
            .timeLimit(.minutes(90)),
            .enabled(
                if: TemplateSettings.windowsBase != nil,
                "Set OSMATES_WINDOWS_BASE to the Windows suite's base to clone."
            ))
        func makesAWindowsMachineFromATemplateOnTheEngine() async throws {
            let environment = try #require(environment)
            let base = try #require(TemplateSettings.windowsBase)
            let source = name("wintemplate")
            defer { environment.remove(source) }
            _ = try environment.run(environment.cli, "vm", "clone", base, source)

            let template = try Self.decoded(try environment.run(environment.cli, "template", "make", source, "--json"))
            #expect(template.isTemplate && template.engine == .hypervisor)

            let file = #"C:\ProgramData\OSMatesTemplateCheck.bin"#
            try await makesAMachine(
                from: template,
                write: [
                    "powershell.exe", "-NoProfile", "-Command",
                    "$b = New-Object byte[] 67108864; (New-Object Random).NextBytes($b); "
                        + "[IO.File]::WriteAllBytes('\(file)', $b); (Get-FileHash -Algorithm SHA256 '\(file)').Hash",
                ],
                read: [
                    "powershell.exe", "-NoProfile", "-Command", "(Get-FileHash -Algorithm SHA256 '\(file)').Hash",
                ],
                in: environment)
        }
    }
}
