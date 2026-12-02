import Foundation
import OSMatesClients
import OSMatesDomain
import OSMatesMCP
import OSMatesPlatform
import OSMatesTesting
import Testing

// ADR-0104: every action's command is one the command line takes, and every call one of MCP's tools with arguments it
// takes, as docs/reference has them.
@Suite(.timeLimit(.minutes(1))) struct RecoveryReferenceTests {
    static let actions = RecoveryActionSamples.all + RecoveryActionSamples.variants

    // A page's URL and the Login Items path are no commands of OSMates (ADR-0106).
    @Test func everyCommandIsOneTheCommandLineTakes() throws {
        let root = try ReferenceTests.cli()
        var unchecked = Set<RecoveryAction.Kind>()
        for action in Self.actions {
            guard let command = CommandLineRecovery.command(for: action), command.hasPrefix("osmates ") else {
                unchecked.insert(action.kind)
                continue
            }
            for part in command.components(separatedBy: " && ") {
                let words = try #require(ReferenceTests.words(part))
                #expect(ReferenceTests.problem(with: words, in: root) == nil, "\(part)")
            }
        }
        #expect(unchecked == [.openPage, .openLoginItems])
    }

    @Test func everyCallIsAToolWithArgumentsItTakes() throws {
        let vocabulary = try ReferenceVocabulary(repository: ReferenceTests.repository)
        for action in Self.actions {
            let (calls, needs) = MCPRecovery.calls(for: action)
            for call in calls {
                let taken = try #require(vocabulary.arguments[call.tool], "\(call.tool)")
                #expect(Set(call.arguments.keys).isSubset(of: taken), "\(call.tool): \(call.arguments.keys)")
            }
            if let last = calls.last {
                #expect(Set(needs).isSubset(of: vocabulary.arguments[last.tool] ?? []), "\(action)")
            }
        }
    }
}

// ADR-0104: the Mac's macOS, and the one a guest's network last connected on, in osmatesd's defaults.
@Suite struct DefaultsHostSystemHistoryTests {
    @Test func readsThisMacsMacOS() {
        let system = DefaultsHostSystemHistory().current()
        let version = ProcessInfo.processInfo.operatingSystemVersion
        #expect(system.version.hasPrefix("\(version.majorVersion).\(version.minorVersion)"))
        #expect(!system.build.isEmpty)
        #expect(SystemHostFacts.system.description == "\(system.version) (\(system.build))")
    }

    @Test func recordsAndReadsBackTheLastNetworkedSystem() throws {
        let suite = "com.osmates.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = DefaultsHostSystemHistory(suite: suite)
        #expect(history.lastNetworked() == nil)

        history.recordNetworked(HostSystem(version: "27.0", build: "26A428"))

        #expect(history.lastNetworked() == HostSystem(version: "27.0", build: "26A428"))
        #expect(
            defaults.dictionary(forKey: "LastNetworkedSystem") as? [String: String] == [
                "version": "27.0", "build": "26A428",
            ])
    }
}
