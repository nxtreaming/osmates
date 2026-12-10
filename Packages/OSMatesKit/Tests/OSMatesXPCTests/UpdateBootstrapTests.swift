import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import OSMatesMCP
import Testing
import XPC

@testable import OSMatesXPC

// ADR-0093 point 4: what two builds share stays as Fixtures/update-bootstrap.json has it from the first release on. A
// change here is a change to every release Sparkle updates from.
@Suite struct UpdateBootstrapTests {
    static var fixture: [String: Any] {
        guard let url = Bundle.module.url(forResource: "Fixtures/update-bootstrap", withExtension: "json"),
            let data = try? Data(contentsOf: url),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return object
    }

    static func section(_ path: String...) -> [String: Any] {
        path.reduce(fixture) { object, key in object[key] as? [String: Any] ?? [:] }
    }

    // A LaunchAgent's property list as the app carries it, from its target's folder in the repository.
    static func plist(_ name: String, in folder: String = "OSMatesDaemon") -> [String: Any] {
        let file = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "\(folder)/\(name)")
        guard let data = try? Data(contentsOf: file),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return [:] }
        return plist
    }

    static var launchAgentPlist: [String: Any] { plist(UpdateBootstrap.launchAgentPlist) }
    static var loginAgentPlist: [String: Any] { plist(UpdateBootstrap.loginAgentPlist) }
    static var remoteAgentPlist: [String: Any] { plist(UpdateBootstrap.remoteAgentPlist, in: "OSMatesRemoteHelper") }

    @Test func theNamesMatchTheFixture() throws {
        let agent = Self.section("launchAgent")
        let services = try #require(agent["machServices"] as? [String: String])
        let identifiers = try #require(agent["signingIdentifiers"] as? [String: String])

        #expect(agent["plist"] as? String == UpdateBootstrap.launchAgentPlist)
        #expect(agent["folder"] as? String == UpdateBootstrap.launchAgentFolder)
        #expect(agent["label"] as? String == UpdateBootstrap.label)
        #expect(agent["bundleProgram"] as? String == UpdateBootstrap.bundleProgram)
        for role in PeerRole.allCases {
            #expect(services[role.rawValue] == role.machServiceName)
            #expect(identifiers[role.rawValue] == role.signingIdentifier)
        }
        #expect(identifiers["daemon"] == DaemonContract.daemonIdentifier)
        #expect(Self.launchAgentPlist["Label"] as? String == UpdateBootstrap.label)
        #expect(Self.launchAgentPlist["BundleProgram"] as? String == UpdateBootstrap.bundleProgram)
        let listed = try #require(Self.launchAgentPlist["MachServices"] as? [String: Bool])
        #expect(Set(listed.keys) == Set(services.values))
        #expect(listed.count == 6)
        #expect(services["launcher"] == UpdateBootstrap.launcherService)
        #expect(Self.section("envelope") as? [String: String] == ["build": "build", "bootstrap": "bootstrap"])
    }

    // ADR-0123 point 3: launchd runs the login job each time it loads it, and never runs osmatesd at a load, so a start
    // on demand or after a crash runs no login job.
    @Test func theLoginJobRunsAtLoadAndOsmatesdDoesNot() throws {
        let login = Self.section("loginAgent")
        #expect(login["plist"] as? String == UpdateBootstrap.loginAgentPlist)
        #expect(login["label"] as? String == UpdateBootstrap.loginLabel)
        #expect(login["bundleProgram"] as? String == UpdateBootstrap.bundleProgram)
        let plist = Self.loginAgentPlist
        #expect(plist["Label"] as? String == UpdateBootstrap.loginLabel)
        #expect(plist["BundleProgram"] as? String == UpdateBootstrap.bundleProgram)
        #expect(plist["ProgramArguments"] as? [String] == login["programArguments"] as? [String])
        #expect(plist["ProgramArguments"] as? [String] == ["osmatesd", LoginJob.argument])
        #expect(plist["RunAtLoad"] as? Bool == true)
        #expect(plist["ProcessType"] as? String == "Background")
        #expect(plist["AssociatedBundleIdentifiers"] as? [String] == [UpdateBootstrap.appIdentifier])
        #expect(plist["MachServices"] == nil && plist["KeepAlive"] == nil)
        let daemon = Self.launchAgentPlist
        #expect(daemon["RunAtLoad"] == nil && daemon["KeepAlive"] == nil)
        #expect(PeerRole.login.machServiceName == UpdateBootstrap.loginService)
        #expect(PeerRole.login.signingIdentifier == UpdateBootstrap.daemonIdentifier)
    }

    // Remote's service, its helper's identifier and LaunchAgent are there before the helper serves anything, so that
    // the helper comes later without a change to what the first release keeps.
    @Test func remoteServiceIdentifierAndHelperAgentAreInTheBootstrap() throws {
        let services = try #require(Self.section("launchAgent")["machServices"] as? [String: String])
        let identifiers = try #require(Self.section("launchAgent")["signingIdentifiers"] as? [String: String])
        #expect(services["remote"] == "com.osmates.OSMates.Daemon.remote")
        #expect(identifiers["remote"] == "com.osmates.OSMates.Remote")
        #expect(PeerRole.remote.machServiceName == UpdateBootstrap.remoteService)
        #expect(PeerRole.remote.signingIdentifier == UpdateBootstrap.remoteIdentifier)
        let daemonServices = try #require(Self.launchAgentPlist["MachServices"] as? [String: Bool])
        #expect(daemonServices[UpdateBootstrap.remoteService] == true)

        let remote = Self.section("remoteAgent")
        #expect(remote["plist"] as? String == UpdateBootstrap.remoteAgentPlist)
        #expect(remote["label"] as? String == UpdateBootstrap.remoteLabel)
        #expect(remote["bundleProgram"] as? String == UpdateBootstrap.remoteBundleProgram)
        let plist = Self.remoteAgentPlist
        #expect(plist["Label"] as? String == UpdateBootstrap.remoteLabel)
        #expect(plist["BundleProgram"] as? String == UpdateBootstrap.remoteBundleProgram)
        // A clean exit is not started again; the one service is there so that osmatesd can start the helper.
        #expect(plist["RunAtLoad"] as? Bool == true)
        #expect(plist["KeepAlive"] as? [String: Bool] == ["SuccessfulExit": false])
        #expect(plist["MachServices"] as? [String: Bool] == [UpdateBootstrap.remoteLabel: true])
        #expect(plist["AssociatedBundleIdentifiers"] as? [String] == [UpdateBootstrap.appIdentifier])
        #expect(plist["ProcessType"] as? String == "Interactive")
    }

    static let identity = ServiceIdentity(
        build: AppBuild(version: "0.2.0", signature: "aaaa1111", engine: "e1"),
        application: "/Applications/OSMates.app", processIdentifier: 512, phase: .outdated)

    static let plan = UpdatePlan(
        phase: .draining, room: 100 << 30,
        items: [
            UpdatePlan.Item(
                id: "A1B2C3D4-0000-4000-8000-000000000001", name: "debian", kind: .machine, library: true,
                engineRevision: "e1", memory: 4 << 30, state: "running", step: .suspending),
            UpdatePlan.Item(
                id: "job-0123456789ab", name: "vm exec debian", kind: .job, state: "running on debian"),
            UpdatePlan.Item(
                id: "A1B2C3D4-0000-4000-8000-000000000002", name: "windows", kind: .foreignMachine, library: true,
                engine: true, engineRevision: "e1", memory: 8 << 30, state: "running",
                refusal: "it is still starting", build: "0.1.0 (cccc3333)", step: .failed,
                reason: "windows cannot be suspended: it is still starting."),
        ])

    static let worker = ForeignWorker(
        machine: VirtualMachineID(UUID(uuidString: "A1B2C3D4-0000-4000-8000-000000000002") ?? UUID()),
        name: "windows", pid: 900, version: "0.1.0", signature: "cccc3333", engineRevision: "e1", state: .running,
        engine: true, memory: 8 << 30, refusal: "it is still starting")

    func expect(
        _ message: XPCDictionary, is name: String, _ part: String, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let expected = Self.section("messages", name)[part] as? NSDictionary
        #expect(expected != nil, "the fixture has messages.\(name).\(part)", sourceLocation: sourceLocation)
        #expect(Self.json(of: message) == expected, sourceLocation: sourceLocation)
    }

    @Test func everyMessageMatchesTheFixture() throws {
        expect(BootstrapMessages.message(.identity, build: "aaaa1111"), is: "identity", "request")
        expect(BootstrapMessages.identity(Self.identity, build: "aaaa1111"), is: "identity", "reply")
        expect(BootstrapMessages.message(.plan, build: "bbbb2222"), is: "plan", "request")
        expect(BootstrapMessages.plan(Self.plan, build: "aaaa1111"), is: "plan", "reply")
        let choices: [String: UpdateChoice] = [
            "A1B2C3D4-0000-4000-8000-000000000001": .suspend, "job-0123456789ab": .cancel,
        ]
        expect(
            BootstrapMessages.drain(choices, application: "/Applications/OSMates.app", build: "bbbb2222"),
            is: "drain", "request")
        var restarting = Self.identity
        restarting.phase = .restarting
        expect(BootstrapMessages.identity(restarting, build: "aaaa1111", as: .otherBuild), is: "otherBuild", "reply")
        expect(BootstrapMessages.foreignWorker(Self.worker), is: "foreignWorker", "request")
        expect(BootstrapMessages.end(.shutDown, build: "aaaa1111"), is: "end", "request")
        expect(BootstrapMessages.message(.ending, build: "cccc3333"), is: "end", "ending")
        expect(
            BootstrapMessages.refused("windows cannot be suspended: it is still starting.", build: "cccc3333"),
            is: "end", "refused")

        let identity = try #require(Self.message("identity", "reply"))
        #expect(BootstrapMessages.identity(from: identity) == Self.identity)
        let plan = try #require(Self.message("plan", "reply"))
        #expect(BootstrapMessages.plan(from: plan) == Self.plan)
        let drain = try #require(Self.message("drain", "request"))
        #expect(BootstrapMessages.drainRequest(from: drain)?.choices == choices)
        #expect(BootstrapMessages.drainRequest(from: drain)?.application == "/Applications/OSMates.app")
        let worker = try #require(Self.message("foreignWorker", "request"))
        #expect(BootstrapMessages.foreignWorker(from: worker) == Self.worker)
        #expect(BootstrapMessages.way(from: try #require(Self.message("end", "request"))) == .shutDown)
        expect(BootstrapMessages.remoteHandoff(Self.handed, build: "aaaa1111"), is: "remoteHandoff", "request")
        let handed = try #require(Self.message("remoteHandoff", "request"))
        #expect(BootstrapMessages.remoteHandoff(from: handed) == Self.handed)
        let other = try #require(Self.message("otherBuild", "reply"))
        guard case ServiceError.otherBuild(let refusing) = BootstrapMessages.failure(of: other) else {
            Issue.record("otherBuild reads as \(BootstrapMessages.failure(of: other))")
            return
        }
        #expect(refusing == restarting)
    }

    // A drain of osmates-remoted, which an osmatesd of any build reads (ADR-0150 point 9).
    static let handed = [
        RemoteDetachedSession(
            id: RemoteSessionID("0123456789abcdef0123456789abcdef")!,
            credential: .token(RemoteTokenID("tok-0123456789ab")!), era: .legacy, address: "127.0.0.1:52144",
            mcpSession: "fedcba9876543210fedcba9876543210",
            handoff: Data(#"{"answered":[],"lines":[],"replies":[],"unread":""}"#.utf8)),
        RemoteDetachedSession(
            id: RemoteSessionID("00112233445566778899aabbccddeeff")!,
            credential: .token(RemoteTokenID("tok-0123456789ab")!), era: .modern, address: "127.0.0.1:52150"),
        // A paired Mac's `osmates mcp --mac` session (ADR-0151 point 6).
        RemoteDetachedSession(
            id: RemoteSessionID("ffeeddccbbaa99887766554433221100")!,
            credential: .device(
                RemoteDeviceID("mac-0123456789ab")!, client: #"identifier "com.anthropic.claude-code""#),
            era: .stdio, address: "192.168.1.20:52160",
            handoff: Data(#"{"answered":[],"lines":[],"replies":[],"unread":""}"#.utf8), profile: .operator,
            client: AgentClient(
                key: #"identifier "com.anthropic.claude-code""#, kind: .team, name: "claude",
                organization: "Anthropic PBC", signer: "Developer ID Application: Anthropic PBC (Q6L2SF6YDW)",
                reportedName: "Claude Code")),
        // A cloud client's, by its grant (ADR-0194).
        RemoteDetachedSession(
            id: RemoteSessionID("0f1e2d3c4b5a69788796a5b4c3d2e1f0")!,
            credential: .cloud(CloudGrantID("grant-0123456789ab")!), era: .legacy, address: "funnel",
            mcpSession: "00ff00ff00ff00ff00ff00ff00ff00ff"),
    ]

    @Test func theValuesMatchTheFixture() {
        let values = Self.section("values")
        #expect(values["phase"] as? [String] == UpdatePhase.allCases.map(\.rawValue))
        #expect(values["kind"] as? [String] == UpdateItemKind.allCases.filter { $0 != .other }.map(\.rawValue))
        #expect(values["step"] as? [String] == UpdateStep.allCases.map(\.rawValue))
        #expect(values["choice"] as? [String] == UpdateChoice.allCases.map(\.rawValue))
        #expect(values["way"] as? [String] == UpdateBootstrap.EndWay.allCases.map(\.rawValue))
        #expect(
            values["action"] as? [String] == [AfterUpdate.Action.resume.rawValue, AfterUpdate.Action.start.rawValue])
    }

    // The names and keys the bundle's files and the MCP handoff have in the code that writes and reads them.
    @Test func theFilesMatchTheFixture() throws {
        let files = Self.section("files")
        let bundle = MachineBundle(url: URL(filePath: "/Users/me/OSMates/Machines/dev.osmate"))
        #expect(Set(files.keys) == [bundle.workerLock.lastPathComponent, bundle.afterUpdate.lastPathComponent])

        let lock = WorkerLock(pid: 900, build: "0.1.0 (cccc3333)", machine: Self.worker.machine, name: "windows")
        let lockKeys = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(lock)) as? [String: Any])
        #expect(files[bundle.workerLock.lastPathComponent] as? [String] == lockKeys.keys.sorted())

        let mark = AfterUpdate(
            action: .resume, version: "0.2.0", signature: "aaaa1111", opensWindow: false, withoutNetwork: true)
        let markKeys = try #require(JSONSerialization.jsonObject(with: mark.encoded()) as? [String: Any])
        #expect(files[bundle.afterUpdate.lastPathComponent] as? [String] == markKeys.keys.sorted())

        let handoff = Self.section("mcpHandoff")
        let session = MCPHandoff(lines: ["{}"], answered: [.number(1)], unread: Data("x".utf8))
        let sessionKeys = try #require(
            JSONSerialization.jsonObject(with: session.encoded()) as? [String: Any])
        #expect(handoff["variable"] as? String == MCPHandoff.variable)
        #expect(handoff["keys"] as? [String] == sessionKeys.keys.sorted())
    }

    @Test func unknownKeysAreIgnored() throws {
        var json = try #require(Self.section("messages", "identity")["reply"] as? [String: Any])
        json["later"] = "a key of another build"
        var identity = try #require(json["identity"] as? [String: Any])
        identity["arch"] = "arm64"
        json["identity"] = identity

        #expect(BootstrapMessages.identity(from: Self.xpc(json)) == Self.identity)
    }

    @Test func anUnknownChoiceReadsAsWait() throws {
        var json = try #require(Self.section("messages", "drain")["request"] as? [String: Any])
        json["choices"] = [["id": "job-0123456789ab", "choice": "hibernate"]]

        #expect(BootstrapMessages.drainRequest(from: Self.xpc(json))?.choices == ["job-0123456789ab": .wait])
    }

    // MARK: - Between XPC and the fixture's JSON

    static func message(_ name: String, _ part: String) -> XPCDictionary? {
        (section("messages", name)[part] as? [String: Any]).map(xpc)
    }

    static func json(of dictionary: XPCDictionary) -> NSDictionary? {
        dictionary.withUnsafeUnderlyingDictionary { json(of: $0) } as? NSDictionary
    }

    static func json(of object: xpc_object_t) -> Any? {
        let type = xpc_get_type(object)
        if type == XPC_TYPE_DICTIONARY {
            var members: [String: Any] = [:]
            xpc_dictionary_apply(object) { key, value in
                members[String(cString: key)] = json(of: value)
                return true
            }
            return members as NSDictionary
        } else if type == XPC_TYPE_ARRAY {
            return (0..<xpc_array_get_count(object)).compactMap { json(of: xpc_array_get_value(object, $0)) }
        } else if type == XPC_TYPE_STRING {
            return xpc_string_get_string_ptr(object).map { String(cString: $0) }
        } else if type == XPC_TYPE_INT64 {
            return NSNumber(value: xpc_int64_get_value(object))
        } else if type == XPC_TYPE_UINT64 {
            return NSNumber(value: xpc_uint64_get_value(object))
        } else if type == XPC_TYPE_BOOL {
            return NSNumber(value: xpc_bool_get_value(object))
        }
        return nil
    }

    // Numbers the bootstrap sends unsigned are those that count bytes.
    static func xpc(_ json: [String: Any]) -> XPCDictionary {
        XPCDictionary(object(json, key: nil))
    }

    private static let unsignedKeys: Set<String> = [UpdateBootstrap.Key.room, UpdateBootstrap.Key.memory]

    private static func object(_ value: Any, key: String?) -> xpc_object_t {
        switch value {
        case let members as [String: Any]:
            let dictionary = xpc_dictionary_create_empty()
            for (key, member) in members {
                xpc_dictionary_set_value(dictionary, key, object(member, key: key))
            }
            return dictionary
        case let elements as [Any]:
            let array = xpc_array_create_empty()
            for element in elements {
                xpc_array_append_value(array, object(element, key: nil))
            }
            return array
        case let text as String:
            return xpc_string_create(text)
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID():
            return xpc_bool_create(number.boolValue)
        case let number as NSNumber where key.map(unsignedKeys.contains) == true:
            return xpc_uint64_create(number.uint64Value)
        case let number as NSNumber:
            return xpc_int64_create(number.int64Value)
        default:
            return xpc_null_create()
        }
    }
}
