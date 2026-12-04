import Foundation
import OSMatesMCP
import Testing

// The `osmates agent` group as the committed reference gives it: a command for every computer-use tool, --json on each,
// flags that are their tool's arguments, and no flag for a host path (ADR-0143).
@Suite(.timeLimit(.minutes(1))) struct AgentCommandReferenceTests {
    // The words of the actions the one-action commands build, which no tool property names; a drag's end display is
    // no path of the Mac.
    static let actionWords: Set<String> = ["button", "count", "holding", "dx", "dy", "repeating", "to-display"]

    // Each command of the group by its path below `osmates agent`, as cli.json gives it.
    static func commands() throws -> [(path: String, info: [String: Any])] {
        let reference = try #require(try ReferenceTests.json("docs/reference/cli.json") as? [String: Any])
        let root = try #require(reference["command"] as? [String: Any])
        let agent = try #require(
            (root["subcommands"] as? [[String: Any]])?.first { $0["commandName"] as? String == "agent" })
        func leaves(_ info: [String: Any], _ path: [String]) -> [(path: String, info: [String: Any])] {
            let subcommands = info["subcommands"] as? [[String: Any]] ?? []
            guard !subcommands.isEmpty else { return [(path.joined(separator: " "), info)] }
            return subcommands.flatMap { leaves($0, path + [$0["commandName"] as? String ?? ""]) }
        }
        return (agent["subcommands"] as? [[String: Any]] ?? []).flatMap {
            leaves($0, [$0["commandName"] as? String ?? ""])
        }
    }

    static func arguments(of info: [String: Any]) -> [[String: Any]] {
        info["arguments"] as? [[String: Any]] ?? []
    }

    static func longNames(of argument: [String: Any]) -> [String] {
        (argument["names"] as? [[String: Any]] ?? []).filter { $0["kind"] as? String == "long" }.compactMap {
            $0["name"] as? String
        }
    }

    // api.json's commands of the group, by their path below `osmates agent`.
    static func api() throws -> [String: [String: Any]] {
        let api = try #require(try ReferenceTests.json("docs/reference/api.json") as? [String: Any])
        let commands = try #require((api["cli"] as? [String: Any])?["commands"] as? [[String: Any]])
        var found: [String: [String: Any]] = [:]
        for command in commands {
            guard let name = command["command"] as? String, name.hasPrefix("agent ") else { continue }
            found[String(name.dropFirst("agent ".count))] = command
        }
        return found
    }

    static func inputProperties() throws -> [String: Set<String>] {
        let reference = try #require(try ReferenceTests.json("docs/reference/mcp.json") as? [String: Any])
        var properties: [String: Set<String>] = [:]
        for tool in reference["tools"] as? [[String: Any]] ?? [] {
            guard let name = tool["name"] as? String,
                let schema = (tool["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]
            else { continue }
            properties[name] = Set(schema.keys)
        }
        return properties
    }

    @Test func everyComputerUseToolHasATypedCommand() throws {
        let tools = Set(try Self.api().values.compactMap { $0["tool"] as? String })
        #expect(tools.isSuperset(of: VirtualMachineToolbox.computerUseTools))
        #expect(try Self.api()["call"]?["tool"] as? String == "<tool>")
    }

    @Test func everyCommandButToolsAndGuideTakesJSON() throws {
        let commands = try Self.commands()
        #expect(commands.count == 19, "16 typed commands, call, tools and guide")
        for (path, info) in commands {
            let takesJSON = Self.arguments(of: info).contains { Self.longNames(of: $0).contains("json") }
            #expect(takesJSON == !["tools", "guide"].contains(path), "\(path)")
        }
    }

    @Test func everyFlagIsAnArgumentOfItsTool() throws {
        let api = try Self.api()
        let properties = try Self.inputProperties()
        for (path, info) in try Self.commands() {
            guard let tool = api[path]?["tool"] as? String, tool != "<tool>" else { continue }
            let known = try #require(properties[tool], "\(path): \(tool)")
            for argument in Self.arguments(of: info) {
                for name in Self.longNames(of: argument) where name != "json" {
                    let property = name.replacingOccurrences(of: "-", with: "_")
                    #expect(
                        known.contains(property) || Self.actionWords.contains(name),
                        "osmates agent \(path) --\(name) is no argument of \(tool)")
                }
            }
        }
    }

    // No flag names a file of the Mac: images go to the command's own folder, and --image is base64, as the tool takes
    // it. `call` passes a tool's own arguments, paths included, as MCP does.
    @Test func noAgentCommandHasAHostPathFlag() throws {
        let words = ["output", "path", "file", "dir", "folder", "to"]
        for (path, info) in try Self.commands() {
            for argument in Self.arguments(of: info) {
                let names = Self.longNames(of: argument) + [argument["valueName"] as? String ?? ""]
                for name in names where !Self.actionWords.contains(name) {
                    let parts = name.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)
                    #expect(Set(parts).isDisjoint(with: words), "osmates agent \(path) takes \(name)")
                }
                if Self.longNames(of: argument).contains("image") {
                    #expect((argument["abstract"] as? String)?.contains("base64") == true, "\(path) --image")
                }
            }
        }
    }

    @Test func apiJSONGivesEachCommandItsToolsOutput() throws {
        let reference = ReferenceTests.repository.appending(path: "docs/reference")
        for (path, command) in try Self.api() where path != "call" {
            let tool = try #require(command["tool"] as? String, "\(path)")
            #expect(command["form"] as? String == "value", "\(path)")
            let output = try #require(command["output"] as? String, "\(path)")
            #expect(output == "schemas/0/cli/agent/\(path.replacingOccurrences(of: " ", with: "/")).json")
            func schema(_ file: String) throws -> NSDictionary {
                var object = try #require(
                    try JSONSerialization.jsonObject(with: Data(contentsOf: reference.appending(path: file)))
                        as? [String: Any])
                object["$id"] = nil
                return object as NSDictionary
            }
            #expect(try schema(output) == schema("schemas/0/mcp/tools/\(tool)/output.json"), "\(path)")
        }
        let call = try #require(try Self.api()["call"])
        #expect(call["output"] == nil && (call["exitStatuses"] as? [String])?.contains("checkFailed") == true)
    }
}
