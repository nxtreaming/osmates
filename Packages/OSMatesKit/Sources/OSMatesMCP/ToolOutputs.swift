import Foundation
import OSMatesAPI
import OSMatesApplication
import OSMatesDomain

// Only `osmates api-reference` and the tests build these: tools/list carries none (ADR-0120, ADR-0130 point 7). Every
// tool has one, which a result with an image keeps out of MCP's wire and `osmates agent` prints (ADR-0143).
public enum ToolOutputs {
    public enum Failure: Error, Hashable, CustomStringConvertible {
        case unknownTool(String)
        case noDefinition(String)
        case unmarked(GuestPath, String)
        case clash(String)

        public var description: String {
            switch self {
            case .unknownTool(let name): "\(name) has no entry in ToolOutputs."
            case .noDefinition(let name): "\(name) names no definition."
            case .unmarked(let path, let reason): "the guest path \(path) \(reason)."
            case .clash(let name): "two schemas are named \(name)."
            }
        }
    }

    public static func output(of tool: String) throws -> JSONSchema {
        let parts = Parts()
        let root: JSONSchema
        switch tool {
        case "vm_list":
            root = .object(
                [
                    "machines": .array(try parts.agents(VirtualMachineStatus.self)),
                    "creations": .array(try parts.agents(CreationStatus.self)),
                    "templates": .array(try parts.agents(TemplateMachine.self)),
                ], required: ["machines", "creations", "templates"])
        case "vm_info":
            root = try parts.info(failure: true)
        case "vm_forward":
            root = .object(["forwards": .array(try parts.plain(ForwardStatus.self))], required: ["forwards"])
        case "vm_egress":
            root = .object(
                ["egress": try parts.agents(EgressStatus.self, marking: GuestFields.egress)], required: ["egress"])
        case "vm_create":
            root = try parts.handle(.machine)
        case "vm_import":
            var survey = try parts.definition(of: try parts.plain(ImportSurvey.self))
            survey.title = "check"
            root = Self.objects([Self.runningJob, try parts.result(.machine), survey])
        case "vm_clone":
            root = try parts.agents(MachineConfiguration.self, marking: GuestFields.configuration)
        case "vm_delete":
            root = try parts.handle(.deleted)
        case "vm_start":
            root = try parts.handle(.started)
        case "vm_grow_disk":
            root = try parts.handle(.diskGrowth)
        case "vm_suspend":
            root = try parts.handle(.suspended)
        case "vm_sign_in":
            root = .object(["verification": try parts.plain(Verification.self)], required: ["verification"])
        case "vm_resize":
            root = .object(
                [
                    "result": try parts.agents(DisplayResizeResult.self),
                    "verification": try parts.plain(Verification.self),
                ], required: ["result", "verification"])
        case "vm_snapshot":
            root = try parts.handle(.snapshot, alwaysAJob: false)
        case "vm_snapshots":
            root = .object(["snapshots": .array(try parts.snapshotDetails())], required: ["snapshots"])
        case "vm_revert":
            root = try parts.handle(.reverted)
        case "vm_exec":
            root = try parts.handle(.process)
        case "vm_read_file":
            root = .object(
                [
                    "path": .string, "offset": .unsigned, "next_offset": .unsigned, "complete": .boolean,
                    "content": Self.payload,
                ], required: ["path", "offset", "next_offset", "complete", "content"])
        case "vm_write_file":
            root = .object(
                ["path": .string, "bytes": .unsigned, "verification": try parts.plain(Verification.self)],
                required: ["path", "bytes", "verification"])
        case "vm_read_clipboard":
            let image = JSONSchema.object(
                [
                    "width": .unsigned, "height": .unsigned, "shown_width": .unsigned, "shown_height": .unsigned,
                    "format": Self.imageFormat,
                ], required: ["width", "height", "shown_width", "shown_height", "format"])
            root = .object(
                [
                    "sequence": .unsigned, "origin": try parts.plain(ClipboardOrigin.self),
                    "parts": .array(try parts.plain(ClipboardPart.self)), "withheld": .boolean,
                    "text": Self.payload, "files": Self.guestData(.array(.string)), "image": image,
                ], required: ["sequence", "origin", "parts"])
        case "vm_write_clipboard":
            root = .object(
                ["sequence": .unsigned, "verification": try parts.plain(Verification.self)],
                required: ["sequence", "verification"])
        case "vm_push", "vm_pull":
            root = try parts.handle(.transfer)
        case "vm_run":
            root = try parts.handle(.run)
        case "vm_workspace_push":
            root = try parts.handle(.workspace)
        case "vm_workspace_diff":
            root = try parts.handle(.workspaceDiff)
        case "vm_logs":
            root = .object(
                ["source": try parts.plain(MachineLogSource.self), "text": Self.payload], required: ["source", "text"])
        case "vm_events":
            root = .object(
                ["events": .array(try parts.event()), "after": .unsigned], required: ["events", "after"])
        case "screen_capture":
            root = Self.screenshot
        case "screen_wait":
            root = .object(
                ["frame_id": .string, "satisfied": .boolean, "screenshot": Self.screenshot],
                required: ["frame_id", "satisfied"])
        case "input_actions":
            root = .object(
                [
                    "performed": .unsigned, "verification": try parts.plain(Verification.self),
                    "cursor": .object(["x": .integer, "y": .integer], required: ["x", "y"]),
                    "screenshots": .array(Self.screenshot),
                ], required: ["performed"])
        case "screen_text":
            let line = JSONSchema.object(
                ["text": .string, "confidence": .number, "box": Self.box], required: ["text", "confidence", "box"])
            root = .object(
                [
                    "coordinate_space": Self.coordinateSpace, "lines": Self.guestData(.array(line)),
                    "frame_id": .string, "truncated": .enumeration(["budget"]),
                ], required: ["coordinate_space", "lines"])
        case "type_text":
            root = .object(
                ["method": .enumeration(["keys", "paste"]), "verification": try parts.plain(Verification.self)],
                required: ["method", "verification"])
        case "screen_elements":
            let truncations = JSONSchema.enumeration(AccessibilityTruncation.allCases.map(\.rawValue))
            root = .object(
                [
                    "frame_id": .string, "coordinate_space": Self.coordinateSpace,
                    "scope": try parts.plain(AccessibilityScope.self), "walked": .unsigned, "listed": .unsigned,
                    "elapsed_ms": .unsigned, "elements": Self.guestData(.array(try parts.readElement())),
                    "truncated": .enumeration(["budget"] + AccessibilityTruncation.allCases.map(\.rawValue)),
                    "read_id": .string, "mode": try parts.plain(AccessibilityReadMode.self), "since": .string,
                    "removed": Self.guestData(
                        .array(
                            try parts.element().adding("children", .unsigned, required: false)
                                .adding("inside", .unsigned, required: true))),
                    "unchanged": .unsigned, "since_truncated": truncations,
                ],
                required: [
                    "frame_id", "coordinate_space", "scope", "walked", "listed", "elapsed_ms", "elements", "mode",
                ]
            )
        case "element_action":
            root = .object(
                [
                    "pattern": try parts.plain(ElementPattern.self), "answered": .boolean,
                    "effect": try parts.plain(ElementActionEffect.self),
                    "verification": try parts.plain(Verification.self), "coordinate_space": Self.coordinateSpace,
                    "element": Self.guestData(.array(try parts.element())),
                ], required: ["pattern", "answered", "effect", "verification", "coordinate_space"])
        case "job_status":
            return Self.union([Self.runningJob] + (try Parts.everyJobResult()))
        case "job_output":
            root = .object(
                [
                    "job": .string, "stream": .enumeration(["stdout", "stderr"]), "offset": .unsigned,
                    "next_offset": .unsigned, "end": .boolean, "data": Self.payload,
                ], required: ["job", "stream", "offset", "next_offset", "end", "data"])
        case "job_cancel":
            root = .object(["job": .string, "state": try parts.plain(JobState.self)], required: ["job", "state"])
        case "control_acquire":
            root = try parts.plain(MachineLease.self)
        case "control_release":
            root = .object(["vm": .string], required: ["vm"])
        case "vm_stop":
            root = .object(
                [
                    "outcome": .enumeration(["shutdown", "poweredOff", "memoryDiscarded"]), "workspace_diff": .string,
                    "detail": .string,
                ], required: ["outcome"])
        default:
            throw Failure.unknownTool(tool)
        }
        return try parts.document(root)
    }

    // A failed check's own fields sit beside it.
    public static func errorSchema() throws -> JSONSchema {
        let parts = Parts()
        return try parts.document(
            .object(
                [
                    "error": try parts.plain(MCPRecovery.ErrorObject.self), "job": .string,
                    "state": try parts.plain(JobState.self),
                ], required: ["error"]))
    }

    public static func resources() throws -> [APIDocument.Resource] {
        let info = Parts()
        let events = Parts()
        return [
            APIDocument.Resource(
                uriTemplate: "osmates://{vm}/info", schema: try info.document(try info.info(failure: false))),
            APIDocument.Resource(
                uriTemplate: "osmates://{vm}/events", schema: try events.document(.array(try events.event()))),
        ]
    }

    public static func reference() throws -> APIDocument.MCP {
        APIDocument.MCP(
            tools: try VirtualMachineToolbox.allTools.map { tool in
                APIDocument.Tool(name: tool.name, output: try output(of: tool.name))
            }, error: try errorSchema(), resources: try resources())
    }

    // MARK: - Shapes the results build by hand

    // `{"guest_data": ...}`: what the guest made, apart from OSMates' words (ADR-0102).
    public static func guestData(_ value: JSONSchema) -> JSONSchema {
        .object([GuestMarkup.key: value], required: [GuestMarkup.key])
    }

    // GuestMarkup.Payload: the bytes shown, how many there were and were shown, and `encoding` for base64.
    static let payload = JSONSchema.object(
        [GuestMarkup.key: .string, "bytes": .unsigned, "shown": .unsigned, "encoding": .enumeration(["base64"])],
        required: [GuestMarkup.key, "bytes", "shown"])

    static let coordinateSpace = JSONSchema.enumeration(CoordinateSpace.Kind.names)

    static let imageFormat = JSONSchema.enumeration(ScreenshotEncoding.Format.allCases.map(\.rawValue))

    // A screenshot as its text describes it: the image's size, the display's, display pixels per image pixel, and the
    // region of the display it zooms into, [x0, y0, x1, y1] in display pixels.
    static var screenshot: JSONSchema {
        .object(
            [
                "frame_id": .string, "width": .unsigned, "height": .unsigned, "display_width": .unsigned,
                "display_height": .unsigned, "scale": .number, "format": imageFormat, "region": box,
            ], required: ["width", "height", "display_width", "display_height", "scale", "format"])
    }

    static var box: JSONSchema {
        var box = JSONSchema.array(.integer)
        box.minItems = 4
        box.maxItems = 4
        return box
    }

    static var runningJob: JSONSchema {
        var running = JSONSchema.object(
            ["job": .string, "state": .enumeration([JobState.running.rawValue])], required: ["job", "state"])
        running.title = JobState.running.rawValue
        return running
    }

    static var workspace: JSONSchema {
        let path = guestData(.string)
        let change = JSONSchema.enumeration(WorkspaceChange.Change.allCases.map(\.rawValue))
        let report = JSONSchema.object(
            [
                "added": .unsigned, "modified": .unsigned, "deleted": .unsigned, "scanned": .unsigned,
                "returnPaths": .array(
                    .object(
                        [
                            "path": path, "group": .enumeration(ReturnPathGroup.allCases.map(\.rawValue)),
                            "change": change,
                        ], required: ["path", "group", "change"])),
                "links": .array(
                    .object(["path": path, "target": path, "change": change], required: ["path", "target", "change"])),
                "executables": .array(path),
                "leftOut": .array(.object(["path": path, "reason": path], required: ["path", "reason"])),
                "collisions": .array(
                    .object(
                        [
                            "paths": .array(path),
                            "by": .enumeration(WorkspaceReport.Collision.Kind.allCases.map(\.rawValue)),
                        ], required: ["paths", "by"])),
                "cut": .boolean,
            ],
            required: [
                "added", "modified", "deleted", "scanned", "returnPaths", "links", "executables", "leftOut",
                "collisions", "cut",
            ])
        return .object(
            [
                "patch_path": .string, "patch_bytes": .unsigned, "report_path": .string, "report": report,
                "patch": payload,
            ], required: ["patch_path", "patch_bytes", "report_path", "report", "patch"])
    }

    // MARK: - A guest's fields in a schema

    // As markingGuestData wraps them, `sometimes` either; a path's definitions are copied, so others stay unmarked.
    public static func marking(
        _ schema: JSONSchema, at paths: [GuestPath], sometimes: [GuestPath] = [], in definitions: [String: JSONSchema]
    ) throws -> JSONSchema {
        var marked = schema
        for path in paths {
            marked = try mark(marked, path.keys[...], whole: path, always: true, definitions)
        }
        for path in sometimes {
            marked = try mark(marked, path.keys[...], whole: path, always: false, definitions)
        }
        return marked
    }

    private static func mark(
        _ node: JSONSchema, _ keys: ArraySlice<String>, whole: GuestPath, always: Bool,
        _ definitions: [String: JSONSchema]
    ) throws -> JSONSchema {
        var node = node
        if let name = node.referencedName {
            guard let definition = definitions[name] else { throw Failure.unmarked(whole, "names no definition") }
            node = definition
        }
        guard let key = keys.first else {
            guard node.type == .string else { throw Failure.unmarked(whole, "reaches no string") }
            return always ? guestData(node) : .anyOf([node, guestData(node)])
        }
        var reached = false
        let rest = keys.dropFirst()
        if key == "*" {
            if let items = node.items {
                node.items = try mark(items, rest, whole: whole, always: always, definitions)
                reached = true
            }
            if let values = node.additionalProperties {
                node.additionalProperties = try mark(values, rest, whole: whole, always: always, definitions)
                reached = true
            }
        }
        if let property = node.properties?[key] {
            node.properties?[key] = try mark(property, rest, whole: whole, always: always, definitions)
            reached = true
        }
        // A case name is the one key of one branch; an anyOf branch may lack the path.
        for keyword in [\JSONSchema.oneOf, \JSONSchema.anyOf] {
            guard let branches = node[keyPath: keyword] else { continue }
            node[keyPath: keyword] = branches.map { branch in
                guard let marked = try? mark(branch, keys, whole: whole, always: always, definitions) else {
                    return branch
                }
                reached = true
                return marked
            }
        }
        guard reached else { throw Failure.unmarked(whole, "reaches nothing at \(key)") }
        return node
    }

    // MARK: - Parts

    // The types of one result, in the agents' form (GuestData.json) or as `JSONValue(encoding:)` writes them.
    struct Parts {
        let agentTypes = TypeSchema(context: .agents)
        let plainTypes = TypeSchema(context: .commandLine)

        func agents(_ type: any Decodable.Type, marking paths: [GuestPath] = [], sometimes: [GuestPath] = [])
            throws -> JSONSchema
        {
            let schema = try agentTypes.schema(for: type)
            guard !paths.isEmpty || !sometimes.isEmpty else { return schema }
            return try ToolOutputs.marking(schema, at: paths, sometimes: sometimes, in: agentTypes.definitions)
        }

        func plain(_ type: any Decodable.Type) throws -> JSONSchema {
            try plainTypes.schema(for: type)
        }

        // A name the two forms define apart stops.
        func document(_ root: JSONSchema) throws -> JSONSchema {
            var definitions = agentTypes.definitions
            for (name, definition) in plainTypes.definitions {
                if let other = definitions[name], other != definition {
                    throw Failure.clash(name)
                }
                definitions[name] = definition
            }
            var whole = root
            if let name = root.referencedName, let definition = definitions[name] {
                whole = definition
            }
            return whole.reaching(definitions)
        }

        // A snapshot without memory answers at once, without a job.
        func handle(_ kind: JobResult.EncodedCase, alwaysAJob: Bool = true) throws -> JSONSchema {
            ToolOutputs.objects([ToolOutputs.runningJob, try result(kind, alwaysAJob: alwaysAJob)])
        }

        // A job's result as its own tool and job_status give it, titled with its case.
        func result(_ kind: JobResult.EncodedCase, alwaysAJob: Bool = true) throws -> JSONSchema {
            let result: JSONSchema =
                switch kind {
                case .machine: try agents(MachineConfiguration.self, marking: GuestFields.configuration)
                case .deleted: .object()
                case .started: try started()
                case .suspended: try plain(VirtualMachineStatus.self)
                case .snapshot: try snapshot()
                case .reverted: try reverted()
                case .process: try process()
                case .run: try run()
                case .transfer: try plain(TransferResult.self)
                case .clipboard: ToolOutputs.clipboardFiles
                case .compaction: try plain(DiskCompaction.self)
                case .diskGrowth: try plain(DiskGrowthResult.self)
                case .workspace: try plain(WorkspaceRecord.self)
                case .workspaceDiff: ToolOutputs.workspace
                case .exported: try plain(DiskExportResult.self)
                case .moved: try plain(MachineMoveResult.self)
                case .macOSUpdate: try plain(MacOSUpdateResult.self)
                }
            var object = try definition(of: result).adding("job", .string, required: alwaysAJob)
            object.title = kind.rawValue
            return object
        }

        func definition(of schema: JSONSchema) throws -> JSONSchema {
            guard let name = schema.referencedName else { return schema }
            guard let definition = agentTypes.definitions[name] ?? plainTypes.definitions[name] else {
                throw Failure.noDefinition(name)
            }
            return definition
        }

        func info(failure: Bool) throws -> JSONSchema {
            let info = agentTypes.document(try agents(MachineInfo.self, marking: GuestFields.machineInfo))
            guard failure else { return info }
            return info.adding("failure", try plain(MCPRecovery.ErrorObject.self), required: false)
        }

        func started() throws -> JSONSchema {
            var status = plainTypes.document(try plain(VirtualMachineStatus.self))
            status.definitions = nil
            return
                status
                .adding("guest", try agents(GuestInfo.self, marking: GuestFields.guestInfo), required: false)
                .adding("readiness", try agents(GuestReadiness.self, marking: GuestFields.readiness), required: false)
        }

        func snapshot() throws -> JSONSchema {
            try agents(SnapshotRecord.self, marking: GuestFields.snapshot)
        }

        // A guest's snapshot has its name from the guest too.
        func snapshotDetails() throws -> JSONSchema {
            try agents(
                SnapshotDetails.self,
                marking: GuestFields.under("record", GuestFields.snapshot)
                    + GuestFields.under("record", GuestFields.guestSnapshot.filter { $0 != "name" }),
                sometimes: GuestFields.under("record", ["name"]))
        }

        func reverted() throws -> JSONSchema {
            try agents(RevertResult.self, marking: GuestFields.under("savedBefore", GuestFields.snapshot))
        }

        func event() throws -> JSONSchema {
            try agents(VirtualMachineEvent.self, marking: GuestFields.event)
        }

        func process() throws -> JSONSchema {
            .object(
                [
                    "job": .string, "stdout": ToolOutputs.payload, "stderr": ToolOutputs.payload, "timed_out": .boolean,
                    "verification": try plain(Verification.self), "exit_code": .integer, "signal": .integer,
                ], required: ["job", "stdout", "stderr", "timed_out", "verification"])
        }

        func run() throws -> JSONSchema {
            let readiness = agentTypes.document(try agents(GuestReadiness.self, marking: GuestFields.readiness))
            return try process()
                .adding("clone", .string, required: true)
                .adding("machine", .string(format: "uuid"), required: true)
                .adding("copied_out", .array(try plain(TransferResult.self)), required: true)
                .adding("network", readiness.properties?["network"] ?? .object(), required: false)
                .adding("clock", readiness.properties?["clock"] ?? .object(), required: false)
                .adding("workspace", ToolOutputs.workspace, required: false)
        }

        func element() throws -> JSONSchema {
            .object(
                [
                    "ref": .string, "depth": .unsigned, "role": try plain(AccessibilityRole.self), "native": .string,
                    "name": .string, "states": .array(try plain(AccessibilityState.self)),
                    "actions": .array(.enumeration(ElementActionKind.allCases.map(\.toolName))),
                    "id": .string, "value": .string, "value_cut": .boolean, "box": ToolOutputs.box, "app": .string,
                    "cut": .boolean,
                ], required: ["ref", "depth", "role", "native", "name", "states", "actions"])
        }

        // A read's element: a skeleton's has `children`, a changes read's `change`, and a changed one `fields` and
        // what they held in `before`.
        func readElement() throws -> JSONSchema {
            let element = try element().adding("children", .unsigned, required: false)
            let fields = AccessibilityField.allCases.map(\.toolName)
            var before: [String: JSONSchema] = [:]
            for name in fields {
                before[name] = element.properties?[name]
            }
            return try element.adding("change", plain(AccessibilityChange.Kind.self), required: false)
                .adding("fields", .array(.enumeration(fields)), required: false)
                .adding("before", .object(before), required: false)
        }

        // Each its own document: a revert's status is in the agents' form, a suspend's as `JSONValue` writes it.
        static func everyJobResult() throws -> [JSONSchema] {
            try JobResult.EncodedCase.allCases.map { kind in
                let parts = Parts()
                return try parts.document(try parts.result(kind))
            }
        }
    }

    // Branches that are documents of their own, under one `$defs`: a name two branches define apart gets a number.
    static func union(_ branches: [JSONSchema]) -> JSONSchema {
        var definitions: [String: JSONSchema] = [:]
        var roots: [JSONSchema] = []
        for branch in branches {
            // A definition that refers to a renamed one changes too, so the renames grow until none is added.
            var renames: [String: String] = [:]
            var renamed = branch
            repeat {
                let found = renames.count
                for (name, definition) in renamed.definitions ?? [:] where renames[name] == nil {
                    guard let held = definitions[name], held != definition else { continue }
                    var number = 2
                    while let other = definitions["\(name)-\(number)"], other != definition {
                        number += 1
                    }
                    renames[name] = "\(name)-\(number)"
                }
                renamed = branch.rewritten { node in
                    guard let name = node.referencedName, let new = renames[name] else { return node }
                    return .ref(new)
                }
                if renames.count == found { break }
            } while true
            for (name, definition) in renamed.definitions ?? [:] {
                definitions[renames[name] ?? name] = definition
            }
            renamed.definitions = nil
            roots.append(renamed)
        }
        var whole = objects(roots)
        whole.definitions = definitions.isEmpty ? nil : definitions
        return whole
    }

    // An object, one of `branches`: a client takes an output schema whose root is an object only.
    static func objects(_ branches: [JSONSchema]) -> JSONSchema {
        var schema = JSONSchema.anyOf(branches)
        schema.type = .object
        return schema
    }

    static let clipboardFiles = JSONSchema.object(
        ["bytes": .unsigned, "paths": guestData(.array(.string)), "listed": .unsigned, "count": .unsigned],
        required: ["bytes", "paths", "listed", "count"])
}

// Any JSON value but null, as a call's arguments in an action.
extension JSONValue: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema {
        .anyOf([.boolean, .number, .string, .array(.ref("JSONValue")), .map(.ref("JSONValue"))])
    }

    public static var schemaPlaceholder: JSONValue { .string("") }
}
