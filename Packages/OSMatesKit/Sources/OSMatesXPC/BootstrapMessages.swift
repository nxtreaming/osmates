import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import XPC

// The bootstrap's messages as plain XPC values, which every build reads the same (ADR-0093 point 4). A key it does not
// know is ignored; a value it does not know reads as UpdatePlan and UpdatePhase say.
enum BootstrapMessages {
    typealias Key = UpdateBootstrap.Key

    static func message(_ name: UpdateBootstrap.Message, build: String) -> XPCDictionary {
        var dictionary = XPCDictionary()
        dictionary[UpdateBootstrap.bootstrapKey] = name.rawValue
        dictionary[UpdateBootstrap.buildKey] = build
        return dictionary
    }

    static func name(of dictionary: XPCDictionary) -> String? {
        dictionary[UpdateBootstrap.bootstrapKey]
    }

    // MARK: - identity and otherBuild

    static func identity(_ identity: ServiceIdentity, build: String, as name: UpdateBootstrap.Message = .identity)
        -> XPCDictionary
    {
        var dictionary = message(name, build: build)
        dictionary[Key.identity] = encode(identity)
        return dictionary
    }

    static func encode(_ identity: ServiceIdentity) -> XPCDictionary {
        var dictionary = XPCDictionary()
        dictionary[Key.version] = identity.build.version
        dictionary[Key.signature] = identity.build.signature
        if let engine = identity.build.engine {
            dictionary[Key.engine] = engine
        }
        dictionary[Key.application] = identity.application
        dictionary[Key.pid] = Int64(identity.processIdentifier)
        dictionary[Key.phase] = identity.phase.rawValue
        return dictionary
    }

    static func identity(from message: XPCDictionary) -> ServiceIdentity? {
        guard let dictionary: XPCDictionary = message[Key.identity] else { return nil }
        return decodeIdentity(dictionary)
    }

    @Sendable static func identityReply(_ message: XPCDictionary) throws -> ServiceIdentity {
        guard let identity = identity(from: message) else { throw failure(of: message) }
        return identity
    }

    static func decodeIdentity(_ dictionary: XPCDictionary) -> ServiceIdentity? {
        guard let version: String = dictionary[Key.version], let signature: String = dictionary[Key.signature],
            let application: String = dictionary[Key.application], let pid: Int64 = dictionary[Key.pid]
        else { return nil }
        let phase: String = dictionary[Key.phase] ?? ""
        return ServiceIdentity(
            build: AppBuild(version: version, signature: signature, engine: dictionary[Key.engine]),
            application: application, processIdentifier: Int32(truncatingIfNeeded: pid),
            phase: UpdatePhase(reading: phase))
    }

    // MARK: - plan and drain

    static func plan(_ plan: UpdatePlan, build: String) -> XPCDictionary {
        var dictionary = message(.plan, build: build)
        dictionary[Key.plan] = encode(plan)
        return dictionary
    }

    static func encode(_ plan: UpdatePlan) -> XPCDictionary {
        var dictionary = XPCDictionary()
        dictionary[Key.phase] = plan.phase.rawValue
        dictionary[Key.room] = plan.room
        let items = xpc_array_create_empty()
        for item in plan.items {
            encode(item).withUnsafeUnderlyingDictionary { xpc_array_append_value(items, $0) }
        }
        dictionary[Key.items] = items
        return dictionary
    }

    private static func encode(_ item: UpdatePlan.Item) -> XPCDictionary {
        var dictionary = XPCDictionary()
        dictionary[Key.id] = item.id
        dictionary[Key.name] = item.name
        dictionary[Key.kind] = item.kind.rawValue
        dictionary[Key.library] = item.library
        dictionary[Key.engine] = item.engine
        if let revision = item.engineRevision {
            dictionary[Key.engineRevision] = revision
        }
        dictionary[Key.memory] = item.memory
        dictionary[Key.holds] = item.holds
        dictionary[Key.state] = item.state
        if let refusal = item.refusal {
            dictionary[Key.refusal] = refusal
        }
        if let build = item.build {
            dictionary[Key.build] = build
        }
        dictionary[Key.step] = item.step.rawValue
        if let reason = item.reason {
            dictionary[Key.reason] = reason
        }
        return dictionary
    }

    static func plan(from message: XPCDictionary) -> UpdatePlan? {
        guard let dictionary: XPCDictionary = message[Key.plan] else { return nil }
        return decodePlan(dictionary)
    }

    static func decodePlan(_ dictionary: XPCDictionary) -> UpdatePlan? {
        guard let phase: String = dictionary[Key.phase] else { return nil }
        let room: UInt64 = dictionary[Key.room] ?? 0
        let items = elements(of: dictionary[Key.items]).compactMap(decodeItem)
        return UpdatePlan(phase: UpdatePhase(reading: phase), room: room, items: items)
    }

    private static func decodeItem(_ dictionary: XPCDictionary) -> UpdatePlan.Item? {
        guard let id: String = dictionary[Key.id], let name: String = dictionary[Key.name] else { return nil }
        let kind: String = dictionary[Key.kind] ?? ""
        let step: String = dictionary[Key.step] ?? ""
        return UpdatePlan.Item(
            id: id, name: name, kind: UpdateItemKind(reading: kind), library: dictionary[Key.library] ?? false,
            engine: dictionary[Key.engine] ?? false, engineRevision: dictionary[Key.engineRevision],
            memory: dictionary[Key.memory] ?? 0, holds: dictionary[Key.holds] ?? true,
            state: dictionary[Key.state] ?? "", refusal: dictionary[Key.refusal], build: dictionary[Key.build],
            step: UpdateStep(reading: step), reason: dictionary[Key.reason])
    }

    static func drain(
        _ choices: [String: UpdateChoice], application: String, unattended: Bool = false, build: String
    ) -> XPCDictionary {
        var dictionary = message(.drain, build: build)
        dictionary[Key.application] = application
        if unattended {
            dictionary[Key.unattended] = true
        }
        let array = xpc_array_create_empty()
        for (id, choice) in choices.sorted(by: { $0.key < $1.key }) {
            var entry = XPCDictionary()
            entry[Key.id] = id
            entry[Key.choice] = choice.rawValue
            entry.withUnsafeUnderlyingDictionary { xpc_array_append_value(array, $0) }
        }
        dictionary[Key.choices] = array
        return dictionary
    }

    static func drainRequest(from message: XPCDictionary) -> DrainRequest? {
        guard let application: String = message[Key.application] else { return nil }
        var choices: [String: UpdateChoice] = [:]
        for entry in elements(of: message[Key.choices]) {
            guard let id: String = entry[Key.id] else { continue }
            let choice: String = entry[Key.choice] ?? ""
            choices[id] = UpdateChoice(reading: choice)
        }
        return DrainRequest(choices: choices, application: application, unattended: message[Key.unattended] ?? false)
    }

    struct DrainRequest: Sendable {
        var choices: [String: UpdateChoice]
        var application: String
        // `OSMates --finish-update`, with nobody at the Mac.
        var unattended: Bool
    }

    // MARK: - A worker of another build (ADR-0093 point 14)

    // The envelope's build is the worker's signature.
    static func foreignWorker(_ worker: ForeignWorker) -> XPCDictionary {
        var dictionary = message(.foreignWorker, build: worker.signature)
        dictionary[Key.machine] = worker.machine.description
        dictionary[Key.name] = worker.name
        dictionary[Key.pid] = Int64(worker.pid)
        dictionary[Key.version] = worker.version
        if let revision = worker.engineRevision {
            dictionary[Key.engineRevision] = revision
        }
        dictionary[Key.state] = worker.state.rawValue
        dictionary[Key.engine] = worker.engine
        dictionary[Key.memory] = worker.memory
        if let refusal = worker.refusal {
            dictionary[Key.refusal] = refusal
        }
        return dictionary
    }

    // A state another build added reads as running: the worker holds the machine until it says otherwise.
    static func foreignWorker(from message: XPCDictionary) -> ForeignWorker? {
        guard let machine = (message[Key.machine] as String?).flatMap(VirtualMachineID.init),
            let name: String = message[Key.name], let pid: Int64 = message[Key.pid],
            let signature: String = message[UpdateBootstrap.buildKey]
        else { return nil }
        let state: String = message[Key.state] ?? ""
        let version: String = message[Key.version] ?? "unknown"
        return ForeignWorker(
            machine: machine, name: name, pid: Int32(truncatingIfNeeded: pid), version: version,
            signature: signature, engineRevision: message[Key.engineRevision],
            state: VirtualMachineState(rawValue: state) ?? .running, engine: message[Key.engine] ?? false,
            memory: message[Key.memory] ?? 0, refusal: message[Key.refusal])
    }

    static func end(_ way: QuitWay, build: String) -> XPCDictionary {
        var dictionary = message(.end, build: build)
        dictionary[Key.way] = (way == .shutDown ? UpdateBootstrap.EndWay.shutDown : .suspend).rawValue
        return dictionary
    }

    // A way another build added reads as a suspend, which keeps the most.
    static func way(from message: XPCDictionary) -> QuitWay {
        let way: String? = message[Key.way]
        return way == UpdateBootstrap.EndWay.shutDown.rawValue ? .shutDown : .suspend
    }

    // MARK: - osmates-remoted's drain (ADR-0150 point 9)

    static func remoteHandoff(_ sessions: [RemoteDetachedSession], build: String) -> XPCDictionary {
        var dictionary = message(.remoteHandoff, build: build)
        let array = xpc_array_create_empty()
        for detached in sessions {
            var entry = XPCDictionary()
            entry[Key.session] = detached.id.rawValue
            switch detached.credential {
            case .token(let token):
                entry[Key.token] = token.rawValue
            case .cloud(let grant):
                entry[Key.grant] = grant.rawValue
            case .device(let device, let client):
                entry[Key.device] = device.rawValue
                entry[Key.client] = client
                if let found = detached.client, found.key == client {
                    entry[Key.clientKind] = found.kind.rawValue
                    entry[Key.clientName] = found.name
                    for (key, value) in [
                        (Key.clientOrganization, found.organization), (Key.clientSigner, found.signer),
                        (Key.clientReportedName, found.reportedName),
                    ] {
                        if let value { entry[key] = value }
                    }
                }
            }
            if let profile = detached.profile {
                entry[Key.profile] = profile.rawValue
            }
            entry[Key.era] = detached.era.rawValue
            entry[Key.address] = detached.address
            if let mcpSession = detached.mcpSession {
                entry[Key.mcpSession] = mcpSession
            }
            if let handoff = detached.handoff {
                entry[Key.handoff] = String(decoding: handoff, as: UTF8.self)
            }
            entry.withUnsafeUnderlyingDictionary { xpc_array_append_value(array, $0) }
        }
        dictionary[Key.sessions] = array
        return dictionary
    }

    // An era another build added reads as 2026-07-28's, whose clients come back by their token alone.
    static func remoteHandoff(from message: XPCDictionary) -> [RemoteDetachedSession] {
        elements(of: message[Key.sessions]).compactMap { entry in
            guard let session = (entry[Key.session] as String?).flatMap(RemoteSessionID.init) else { return nil }
            let credential: RemoteCredentialID
            var client: AgentClient?
            if let token = (entry[Key.token] as String?).flatMap(RemoteTokenID.init) {
                credential = .token(token)
            } else if let grant = (entry[Key.grant] as String?).flatMap(CloudGrantID.init) {
                credential = .cloud(grant)
            } else if let device = (entry[Key.device] as String?).flatMap(RemoteDeviceID.init),
                let key: String = entry[Key.client], !key.isEmpty
            {
                credential = .device(device, client: key)
                // Without its kind and name the session can't open as its client: the next osmatesd ends it.
                if let kind = (entry[Key.clientKind] as String?).flatMap(AgentClient.Kind.init(rawValue:)),
                    let name: String = entry[Key.clientName]
                {
                    client = AgentClient(
                        key: key, kind: kind, name: name, organization: entry[Key.clientOrganization],
                        signer: entry[Key.clientSigner], reportedName: entry[Key.clientReportedName])
                }
            } else {
                return nil
            }
            let era = (entry[Key.era] as String?).flatMap(RemoteEra.init(rawValue:)) ?? .modern
            let handoff: String? = entry[Key.handoff]
            return RemoteDetachedSession(
                id: session, credential: credential, era: era, address: entry[Key.address] ?? "",
                mcpSession: entry[Key.mcpSession], handoff: handoff.map { Data($0.utf8) },
                profile: (entry[Key.profile] as String?).flatMap(AgentProfile.init(rawValue:)), client: client)
        }
    }

    static func refused(_ reason: String, build: String) -> XPCDictionary {
        var dictionary = message(.refused, build: build)
        dictionary[Key.reason] = reason
        return dictionary
    }

    private static func elements(of array: xpc_object_t?) -> [XPCDictionary] {
        guard let array, xpc_get_type(array) == XPC_TYPE_ARRAY else { return [] }
        return (0..<xpc_array_get_count(array)).compactMap { index in
            let value = xpc_array_get_value(array, index)
            return xpc_get_type(value) == XPC_TYPE_DICTIONARY ? XPCDictionary(value) : nil
        }
    }
}
