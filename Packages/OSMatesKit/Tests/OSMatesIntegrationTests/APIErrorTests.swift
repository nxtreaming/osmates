import Foundation
import OSMatesDomain
import Testing

// Host only: the stopped machines are library machines this suite makes and deletes, never started (ADR-0130).
extension IntegrationTests {
    @Suite(.serialized) struct APIErrors {
        let environment = IntegrationEnvironment.current

        static func error(_ ended: IntegrationEnvironment.Finished) throws -> [String: Any] {
            let last = try #require(ended.errors.split(whereSeparator: \.isNewline).last)
            let object = try #require(try JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any])
            #expect(Array(object.keys) == ["error"])
            return try #require(object["error"] as? [String: Any])
        }

        // osmatesd's own answer for `vm info`, and the command line's lookup of a running machine for `vm exec`.
        @Test(.timeLimit(.minutes(2))) func aMissingMachineIsNoSuchMachine() throws {
            let environment = try #require(environment)
            let info = try IntegrationEnvironment.finished(environment.cli, ["vm", "info", "dv09-missing", "--json"])
            #expect(info.status == 1, "\(info.status): \(info.errors)")
            #expect(info.outputData.isEmpty)
            let error = try Self.error(info)
            #expect(error["code"] as? String == "noSuchMachine")
            #expect(error["kind"] as? String == "failed")
            #expect((error["actions"] as? [Any])?.isEmpty == true)

            let exec = try IntegrationEnvironment.finished(
                environment.cli, ["vm", "exec", "dv09-missing", "--json", "--", "true"])
            #expect(exec.status == 125, "vm exec's own failure: \(exec.status): \(exec.errors)")
            #expect(exec.outputData.isEmpty)
            let lookup = try Self.error(exec)
            #expect(lookup["code"] as? String == "noSuchMachine")
            #expect(lookup["kind"] as? String == "failed")
        }

        @Test(.timeLimit(.minutes(10))) func aStoppedMachineSaysHowToStartIt() throws {
            let environment = try #require(environment)
            let name = "api-errors-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates")
            defer { environment.delete(name) }

            let ended = try IntegrationEnvironment.finished(
                environment.cli, ["vm", "exec", name, "--json", "--", "true"])
            #expect(ended.status == 125, "vm exec's own failure: \(ended.status): \(ended.errors)")
            #expect(ended.outputData.isEmpty)
            let error = try Self.error(ended)
            #expect(error["code"] as? String == "machineNotRunning")
            let actions = try #require(error["actions"] as? [[String: Any]])
            #expect(actions.first?["command"] as? String == "osmates vm start \(name)")
            #expect(actions.first?["destructive"] as? Bool == false)

            let text = try IntegrationEnvironment.finished(environment.cli, ["vm", "exec", name, "--", "true"])
            #expect(text.status == 125)
            #expect(text.errors.contains("To start \(name): osmates vm start \(name)"), "\(text.errors)")
        }

        // A refusal found while the command runs is wrongInput, 65, as the error object; nothing is read first.
        @Test(.timeLimit(.minutes(2))) func aRefusalWhileRunningIsWrongInput() throws {
            let environment = try #require(environment)
            let folder = FileManager.default.temporaryDirectory.appending(path: "api-errors-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let existing = folder.appending(path: "taken.zip")
            try Data("kept".utf8).write(to: existing)

            let ended = try IntegrationEnvironment.finished(
                environment.cli, ["diagnostics", "--output", existing.path(percentEncoded: false), "--json"])
            #expect(ended.status == 65, "\(ended.status): \(ended.errors)")
            #expect(ended.outputData.isEmpty)
            let error = try Self.error(ended)
            #expect(error["kind"] as? String == "wrongInput")
            #expect(error["code"] == nil)
            #expect(try Data(contentsOf: existing) == Data("kept".utf8))
        }

        // A wrong command line stays ArgumentParser's text and 64, with --json too, whether the parser or a
        // command's validate() finds it.
        @Test(.timeLimit(.minutes(2))) func aWrongCommandLineIsUsageText() throws {
            let environment = try #require(environment)
            for arguments in [
                ["vm", "info", "--json", "--no-such-flag"],
                ["vm", "elements", "dv09-missing", "--timeout", "99", "--json"],
            ] {
                let ended = try IntegrationEnvironment.finished(environment.cli, arguments)
                #expect(ended.status == 64, "\(arguments): \(ended.status): \(ended.errors)")
                #expect(ended.outputData.isEmpty)
                let last = ended.errors.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
                #expect(
                    (try? JSONSerialization.jsonObject(with: Data(last.utf8))) == nil, "\(arguments): \(ended.errors)")
            }
        }

        // The machine it makes has events of its own, so the check never passes on nothing.
        @Test(.timeLimit(.minutes(10))) func eventsAreJSONLines() throws {
            let environment = try #require(environment)
            let name = "api-events-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates")
            defer { environment.delete(name) }

            let output = try environment.run(environment.cli, "vm", "events", name, "--json")
            let lines = output.split(separator: "\n")
            #expect(!lines.isEmpty, "no events for \(name)")
            for line in lines {
                let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                #expect(object?["sequence"] is NSNumber && object?["kind"] != nil, "\(line)")
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let events = try lines.map { try decoder.decode(VirtualMachineEvent.self, from: Data($0.utf8)) }
            #expect(events.count == lines.count)
            #expect(events.contains { $0.name == name && $0.kind == .created }, "\(output)")
        }
    }
}
