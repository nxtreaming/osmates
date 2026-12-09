import Foundation

// What a record keeps of a request: names, counts, bytes and digests, never a secret, an argument, typed or pasted text,
// a clipboard or a file's content (ADR-0098 point 3).
public enum AuditDetail {
    public typealias Detail = [String: AuditValue]

    // The program, how many arguments and the names of the environment's variables; the arguments' text stays out,
    // since a hash of a short command line can be guessed.
    public static func exec(_ process: GuestProcessRequest, input: Data? = nil) -> Detail {
        var detail: Detail = [
            "program": AuditValue(process.arguments.first ?? ""),
            "argc": AuditValue(process.arguments.count),
        ]
        if !process.environment.isEmpty {
            detail["env"] = .texts(process.environment.keys.sorted())
        }
        if let folder = process.workingDirectory {
            detail["cwd"] = AuditValue(folder)
        }
        if let user = process.user {
            detail["user"] = AuditValue(user)
        }
        if process.runsOnDesktop {
            detail["desktop"] = true
        }
        if let architecture = process.architecture {
            detail["architecture"] = AuditValue(architecture.rawValue)
        }
        if let timeout = process.timeout {
            detail["timeout"] = AuditValue(timeout.components.seconds)
        }
        if let input {
            detail["inputBytes"] = AuditValue(input.count)
        }
        return detail
    }

    // How many actions of each kind, how many characters were typed or pasted, and the frame its points come from
    // (ADR-0108).
    public static func input(_ actions: [InputAction], frame: FrameID? = nil) -> Detail {
        var counts: [String: Int] = [:]
        var typed = 0
        var pasted = 0
        for action in actions {
            counts[name(of: action), default: 0] += 1
            switch action {
            case .type(let text): typed += text.count
            case .keystrokes(let runs): typed += runs.reduce(0) { $0 + $1.keys.count }
            case .paste(let text): pasted += text.count
            default: break
            }
        }
        var detail: Detail = ["actions": .object(counts.mapValues { AuditValue($0) })]
        if typed > 0 {
            detail["typedCharacters"] = AuditValue(typed)
        }
        if pasted > 0 {
            detail["pastedCharacters"] = AuditValue(pasted)
        }
        if let frame {
            detail["frame"] = AuditValue(frame.description)
        }
        return detail
    }

    private static func name(of action: InputAction) -> String {
        switch action {
        case .press: "press"
        case .keyDown: "keyDown"
        case .keyUp: "keyUp"
        case .type: "type"
        case .keystrokes: "keystrokes"
        case .paste: "paste"
        case .move: "move"
        case .click: "click"
        case .buttonDown: "buttonDown"
        case .buttonUp: "buttonUp"
        case .drag: "drag"
        case .scroll: "scroll"
        }
    }

    // Never the password or the product key; a user-data by its size.
    public static func machineRequest(_ request: MachineRequest) -> Detail {
        var detail: Detail = [
            "name": AuditValue(request.name), "template": AuditValue(request.image),
            "cpu": AuditValue(request.cpuCount), "memory": AuditValue(request.memorySize),
            "disk": AuditValue(request.diskSize),
        ]
        if let url = request.imageURL {
            detail["image"] = AuditValue((url.host() ?? "") + url.path(percentEncoded: false))
        }
        if let file = request.installationFileName {
            detail["file"] = AuditValue(file)
        }
        if let user = request.user {
            detail["account"] = AuditValue(user)
        }
        if !request.authorizedKeys.isEmpty {
            detail["authorizedKeys"] = AuditValue(request.authorizedKeys.count)
        }
        if let userData = request.userData {
            detail["userDataBytes"] = AuditValue(userData.content.count)
        }
        if request.enablesRemoteLogin {
            detail["remoteLogin"] = true
        }
        if let clipboard = request.clipboard {
            detail["clipboard"] = AuditValue(clipboard.rawValue)
        }
        if let edition = request.windows?.edition {
            detail["windows"] = .object(["edition": AuditValue(edition)])
        }
        // As given; nil values are the Mac's (ADR-0125).
        if let locale = request.locale, !locale.isEmpty {
            detail["locale"] = .object(localeChoices(locale))
        }
        if request.productKey != nil {
            detail["productKey"] = true
        }
        if let secureBoot = request.secureBoot {
            detail["secureBoot"] = AuditValue(secureBoot)
        }
        return detail
    }

    private static func localeChoices(_ choices: LocaleChoices) -> Detail {
        var detail: Detail = [:]
        if let languages = choices.languages {
            detail["languages"] = .list(languages.map { AuditValue($0) })
        }
        if let region = choices.region {
            detail["region"] = AuditValue(region)
        }
        if let keyboards = choices.keyboards {
            detail["keyboards"] = .list(keyboards.map { AuditValue($0) })
        }
        if let timeZone = choices.timeZone {
            detail["timeZone"] = AuditValue(timeZone)
        }
        return detail
    }

    public static func clone(_ request: CloneRequest) -> Detail {
        var detail: Detail = ["name": AuditValue(request.name)]
        if let source = request.source {
            detail["source"] = AuditValue(source)
        }
        if let snapshot = request.snapshot {
            detail["snapshot"] = AuditValue(snapshot)
        }
        if request.isEphemeral {
            detail["ephemeral"] = true
        }
        if let owner = request.ownerProcess {
            detail["ownerProcess"] = AuditValue(owner)
        }
        if request.boundToSession {
            detail["boundToSession"] = true
        }
        if request.keepsIdentifier {
            detail["keepsIdentifier"] = true
        }
        if request.force {
            detail["force"] = true
        }
        if let clipboard = request.clipboard {
            detail["clipboard"] = AuditValue(clipboard.rawValue)
        }
        if let shares = request.shares {
            detail["shares"] = .list(shares.map { .object(share($0)) })
        }
        return detail
    }

    public static func run(_ request: RunRequest) -> Detail {
        var detail: Detail = ["process": .object(exec(request.process))]
        if let source = request.source {
            detail["source"] = AuditValue(source)
        }
        if let snapshot = request.snapshot {
            detail["snapshot"] = AuditValue(snapshot)
        }
        if !request.copiesIn.isEmpty {
            detail["copiesIn"] = .list(request.copiesIn.map(copy))
        }
        if !request.copiesOut.isEmpty {
            detail["copiesOut"] = .list(request.copiesOut.map(copy))
        }
        if let workspace = request.workspace {
            detail["workspace"] = AuditValue(workspace.folder)
        }
        if let output = request.diffOutput {
            detail["diffOutput"] = AuditValue(output)
        }
        return detail
    }

    private static func copy(_ copy: FileCopy) -> AuditValue {
        .object(["host": AuditValue(copy.host), "guest": AuditValue(copy.guest)])
    }

    public static func transfer(_ transfer: FileTransfer) -> Detail {
        var detail: Detail = [
            "direction": AuditValue(transfer.direction.rawValue), "host": AuditValue(transfer.paths.host),
            "guest": AuditValue(transfer.paths.guest),
        ]
        if let owner = transfer.owner {
            detail["owner"] = AuditValue(owner)
        }
        return detail
    }

    public static func clipboardTransfer(_ transfer: ClipboardFileTransfer) -> Detail {
        ["direction": AuditValue(transfer.direction.rawValue), "paths": .texts(transfer.paths)]
    }

    public static func fileChunk(path: String, offset: UInt64, bytes: Int) -> Detail {
        ["path": AuditValue(path), "offset": AuditValue(offset), "bytes": AuditValue(bytes)]
    }

    private static func share(_ share: SharedFolder) -> Detail {
        [
            "name": AuditValue(share.name), "folder": AuditValue(share.folder.path(percentEncoded: false)),
            "readOnly": AuditValue(share.readOnly),
        ]
    }

    // Either or both of a machine's new names (ADR-0235).
    private static func renamed(name: String?, hostName: String?) -> Detail {
        var detail: Detail = [:]
        if let name { detail["name"] = AuditValue(name) }
        if let hostName { detail["hostName"] = AuditValue(hostName) }
        return detail
    }

    private static func forward(_ forward: PortForward) -> Detail {
        [
            "key": AuditValue(forward.key.spoken), "guest": AuditValue(String(describing: forward.guest)),
            "guestPort": AuditValue(forward.guestPort),
        ]
    }

    private static func network(_ choice: NetworkChoice, address: IPv4Address?, interface: NetworkInterfaceChoice?)
        -> Detail
    {
        var detail: Detail = ["network": AuditValue(choice.description)]
        if let address { detail["address"] = AuditValue(address.description) }
        if let interface { detail["interface"] = AuditValue(interface.description) }
        return detail
    }

    public static func settingChange(_ change: MachineSettingChange) -> Detail {
        switch change {
        case .rename(let name, let hostName): ["rename": .object(renamed(name: name, hostName: hostName))]
        case .clipboard(let sharing): ["clipboard": AuditValue(sharing.rawValue)]
        case .dragAndDrop(let on): ["dragAndDrop": AuditValue(on)]
        case .appLaunchers(let on): ["appLaunchers": AuditValue(on)]
        case .share(let folder): ["share": .object(share(folder))]
        case .unshare(let name): ["unshare": AuditValue(name)]
        case .shareReadOnly(let name, let readOnly):
            ["shareReadOnly": .object(["name": AuditValue(name), "readOnly": AuditValue(readOnly)])]
        case .shortcuts(let profile): ["shortcuts": AuditValue(profile.rawValue)]
        case .cpuCount(let count): ["cpu": AuditValue(count)]
        case .memorySize(let size): ["memory": AuditValue(size)]
        case .network(let choice, let address, let interface):
            network(choice, address: address, interface: interface)
        case .processorName(let name): ["processorName": AuditValue(name)]
        case .snapshotPolicy(let edit): ["snapshotPolicy": AuditValue(edit.description)]
        case .forward(let added): ["forward": .object(forward(added))]
        case .unforward(let key): ["unforward": AuditValue(key.spoken)]
        case .recording(let setting): ["recording": AuditValue(setting.rawValue)]
        case .mute(let on): ["mute": AuditValue(on)]
        case .microphone(let on): ["microphone": AuditValue(on)]
        case .camera(let on): ["camera": AuditValue(on)]
        // The Mac's camera by what the person named, which is no secret of the guest's.
        case .cameraDevice(let device): ["cameraDevice": AuditValue(device ?? "default")]
        case .keepsMacAwake(let on): ["keepsMacAwake": AuditValue(on)]
        case .startsAtLogin(let on): ["startsAtLogin": AuditValue(on)]
        case .watchdog(let on): ["watchdog": AuditValue(on)]
        case .rosetta(let on): ["rosetta": AuditValue(on)]
        case .acceleratedGraphics(let on): ["acceleratedGraphics": AuditValue(on)]
        case .displayCount(let count): ["displayCount": AuditValue(count)]
        case .highDynamicRange(let on): ["highDynamicRange": AuditValue(on)]
        case .secureBoot(let on): ["secureBoot": AuditValue(on)]
        case .securityKey(let on): ["securityKey": AuditValue(on)]
        case .nestedVirtualization(let on): ["nestedVirtualization": AuditValue(on)]
        case .egress(let edit): ["egress": AuditValue(edit.description)]
        // By the disc's name, not its path (ADR-0152).
        case .disc(let change): ["disc": .object(disc(change))]
        // A grant holds no value; its placeholder is not secret either, and the trail has no need of it (ADR-0160).
        case .grantCredential(let grant):
            [
                "grantCredential": .object([
                    "credential": AuditValue(grant.credential.description),
                    "expiry": AuditValue(grant.expiry.description), "withClones": AuditValue(grant.includesClones),
                ])
            ]
        case .revokeCredential(let credential): ["revokeCredential": AuditValue(credential.description)]
        case .endCredential(let credential, let end):
            [
                "endCredential": .object([
                    "credential": AuditValue(credential.description), "reason": AuditValue(end.reason.rawValue),
                ])
            ]
        }
    }

    // A credential's name, hosts, places and variable, and whether a new value came; never the value (ADR-0160).
    public static func credential(name: String, uses: [CredentialUse], variable: String?) -> Detail {
        var detail: Detail = ["credential": AuditValue(name), "uses": .texts(uses.map(\.description))]
        if let variable {
            detail["variable"] = AuditValue(variable)
        }
        return detail
    }

    public static func credential(name: String, change: CredentialChange) -> Detail {
        var detail: Detail = ["credential": AuditValue(name), "newValue": AuditValue(change.value)]
        if let uses = change.uses {
            detail["uses"] = .texts(uses.map(\.description))
        }
        switch change.variable {
        case .set(let variable): detail["variable"] = AuditValue(variable)
        case .remove: detail["variable"] = AuditValue("")
        case nil: break
        }
        return detail
    }

    public static func credential(_ request: CredentialGrantRequest) -> Detail {
        let lifetime =
            switch request.lifetime {
            case .duration(let seconds): "\(seconds) s"
            case .untilStop: "until stop"
            case .always: "always"
            }
        return [
            "credential": AuditValue(request.credential), "lifetime": AuditValue(lifetime),
            "withClones": AuditValue(request.includesClones),
        ]
    }

    private static func disc(_ change: DiscChange) -> Detail {
        var detail: Detail = ["drive": AuditValue(change.drive), "force": AuditValue(change.force)]
        if let disc = change.disc {
            detail["insert"] = AuditValue(DiscFile.name(of: disc))
        } else {
            detail["eject"] = true
        }
        return detail
    }

    // A recording's opening, close and removal, which name its index's digest and why (ADR-0101 point 3).
    public static func recording(_ note: RecordingNote) -> Detail {
        switch note {
        case .opened(let id, _, let session, let setting):
            [
                "recording": AuditValue(id.description), "session": AuditValue(session),
                "setting": AuditValue(setting.rawValue),
            ]
        case .closed(let id, _, let reason, let calls, let files, let bytes, let sha256):
            [
                "recording": AuditValue(id.description), "reason": AuditValue(reason.rawValue),
                "files": AuditValue(files), "bytes": AuditValue(bytes), "sha256": AuditValue(sha256),
            ].merging(calls.map { ["calls": AuditValue($0)] } ?? [:]) { _, new in new }
        case .removed(let id, _, let reason):
            ["recording": AuditValue(id.description), "reason": AuditValue(reason)]
        }
    }

    public static func forwards(adding: [PortForward], removing: [PortForward.Key]) -> Detail {
        var detail: Detail = [:]
        if !adding.isEmpty {
            detail["add"] = .list(adding.map { .object(forward($0)) })
        }
        if !removing.isEmpty {
            detail["remove"] = .texts(removing.map(\.spoken))
        }
        return detail
    }

    public static func answer(_ id: ApprovalID, _ answer: ApprovalAnswer) -> Detail {
        switch answer {
        case .deny:
            return ["question": AuditValue(id.description), "answer": "deny"]
        case .allow(let duration, let scopes, let folder, _):
            var detail: Detail = [
                "question": AuditValue(id.description), "answer": "allow",
                "scopes": .texts(scopes.sorted().map(\.rawValue)),
                "duration": AuditValue(duration?.rawValue ?? "once"),
            ]
            if let folder {
                detail["folder"] = AuditValue(folder)
            }
            return detail
        }
    }

    // Its size and SHA-256: a screenshot is data leaving the guest for the model.
    public static func screenshot(_ screenshot: Screenshot) -> Detail {
        var detail: Detail = [
            "width": AuditValue(screenshot.width), "height": AuditValue(screenshot.height),
            "bytes": AuditValue(screenshot.png.count), "sha256": AuditValue(AuditDigest.sha256Hex(screenshot.png)),
        ]
        if let frame = screenshot.frame {
            detail["frame"] = AuditValue(frame.description)
        }
        if let display = screenshot.display {
            detail["display"] = AuditValue(display)
        }
        return detail
    }

    public static func drain(_ choices: [String: UpdateChoice]) -> Detail {
        ["choices": .object(choices.mapValues { AuditValue($0.rawValue) })]
    }

    public static func start(_ options: StartOptions) -> Detail {
        var detail: Detail = [
            "window": AuditValue(options.opensWindow), "network": AuditValue(!options.withoutNetwork),
        ]
        if options.basicDisplay { detail["basicDisplay"] = AuditValue(true) }
        if options.installsDrivers { detail["installsDrivers"] = AuditValue(true) }
        if options.inRecovery { detail["inRecovery"] = AuditValue(true) }
        return detail
    }

    public static func job(_ request: JobRequest) -> Detail {
        switch request {
        case .createMachine(let machine): machineRequest(machine)
        case .resumeCreation(let name): ["name": AuditValue(name)]
        case .cloneMachine(let request): clone(request)
        case .deleteMachine(let name): ["name": AuditValue(name)]
        case .startMachine(_, let readiness, let options):
            start(options).merging(["readiness": AuditValue(readiness.rawValue)]) { _, new in new }
        case .suspend: [:]
        case .snapshot(_, let name, let memory, let force):
            (name.map { ["name": AuditValue($0), "memory": AuditValue(memory)] } ?? ["memory": AuditValue(memory)])
                .merging(force ? ["force": AuditValue(true)] : [:]) { _, new in new }
        case .revert(_, let snapshot): ["snapshot": AuditValue(snapshot)]
        case .execute(_, let process, let input): exec(process, input: input)
        case .run(let request): run(request)
        case .transfer(let request): transfer(request)
        case .clipboard(let request): clipboardTransfer(request)
        case .compactDisk: [:]
        case .growDisk(_, let size): ["size": AuditValue(size)]
        case .workspacePush(_, let workspace, let replace):
            [
                "folder": AuditValue(workspace.folder), "guestPath": AuditValue(workspace.guestPath ?? ""),
                "replace": AuditValue(replace),
            ]
        case .workspaceDiff(_, let output): output.map { ["output": AuditValue($0)] } ?? [:]
        case .exportDisk(let request):
            ["disk": AuditValue(request.disk), "format": AuditValue(request.format.rawValue)]
        case .moveMachine(let request): ["volume": AuditValue(request.volume)]
        case .updateMacOS(_, let label, let install):
            ["install": AuditValue(install)].merging(label.map { ["label": AuditValue($0)] } ?? [:]) { _, new in new }
        case .updateFirmware(_, let withoutAgent): ["withoutAgent": AuditValue(withoutAgent)]
        case .moveImageCache(let request): ["folder": AuditValue(request.folder ?? "default")]
        // The credential's user alone, never its secret.
        case .pushTemplate(let request):
            image(request.reference.tagged, credential: request.credential)
        case .pullTemplate(let request):
            image(request.reference, credential: request.credential)
                .merging(request.name.map { ["name": AuditValue($0)] } ?? [:]) { _, new in new }
        }
    }

    // A request that carries a secret keeps its error's case, not its text, which can quote what it carries.
    public static func keepsErrorText(of kind: JobKind) -> Bool {
        switch kind {
        case .execute, .run, .createMachine, .resumeCreation, .clipboard, .pushTemplate, .pullTemplate: false
        case .cloneMachine, .deleteMachine, .startMachine, .suspend, .snapshot, .revert, .transfer, .compactDisk,
            .growDisk, .workspacePush, .workspaceDiff, .exportDisk, .moveMachine, .updateMacOS, .updateFirmware,
            .moveImageCache:
            true
        }
    }

    // From the status's structured fields, never its summary or progress, which can hold a command line.
    public static func jobEnd(_ status: JobStatus) -> Detail {
        var detail: Detail = ["kind": AuditValue(status.kind.rawValue), "state": AuditValue(status.state.rawValue)]
        for (stream, bytes) in status.output {
            detail[stream.rawValue + "Bytes"] = AuditValue(bytes)
        }
        if let result = status.result {
            detail.merge(jobResult(result)) { _, new in new }
        }
        if let failure = status.failure {
            if let code = failure.explanation.code {
                detail["failureCode"] = AuditValue(code)
            }
            if keepsErrorText(of: status.kind) {
                detail["failure"] = AuditValue(GuestText.capped(GuestText.escaped(failure.description)))
            }
        }
        return detail
    }

    private static func jobResult(_ result: JobResult) -> Detail {
        switch result {
        case .machine(let machine):
            ["machineID": AuditValue(machine.id.description), "machineName": AuditValue(machine.name)]
        case .deleted(let creation): ["creation": AuditValue(creation)]
        case .started(let status, _, _): ["machineID": AuditValue(status.id.description)]
        case .suspended(let status): ["machineID": AuditValue(status.id.description)]
        case .snapshot(let snapshot): ["snapshot": AuditValue(snapshot.id.uuidString)]
        case .reverted(let revert):
            revert.savedBefore.map { ["savedBefore": AuditValue($0.id.uuidString)] } ?? [:]
        case .process(let state): process(state)
        case .run(let run):
            process(run.exit).merging([
                "clone": AuditValue(run.clone), "copiedOut": .list(run.copiedOut.map { .object(transferResult($0)) }),
            ]) { _, new in new }
        case .transfer(let transfer): transferResult(transfer)
        case .clipboard(let copy): ["bytes": AuditValue(copy.bytes), "items": AuditValue(copy.paths.count)]
        case .compaction: [:]
        case .diskGrowth: [:]
        case .workspace: [:]
        case .workspaceDiff(let diff): ["patch": AuditValue(diff.patchPath), "patchBytes": AuditValue(diff.patchBytes)]
        case .exported(let export): ["written": AuditValue(export.written)]
        case .moved(let move): ["to": AuditValue(move.to), "copied": AuditValue(move.copiedBytes)]
        // The snapshot that goes back, and the versions before and after (ADR-0133).
        case .macOSUpdate(let update): macOSUpdate(update)
        // The builds before and after, the snapshot that goes back and what BitLocker did (ADR-0172).
        case .firmwareUpdate(let update): firmwareUpdate(update)
        case .imageCacheMoved(let move):
            [
                "to": AuditValue(move.status.folder), "copied": AuditValue(move.copiedBytes),
                "items": AuditValue(move.items),
            ]
        case .pushed(let push):
            [
                "reference": AuditValue(push.reference), "digest": AuditValue(push.digest),
                "uploaded": AuditValue(push.uploadedBytes),
            ]
        case .pulled(let pull):
            [
                "machineID": AuditValue(pull.template.id.description), "machineName": AuditValue(pull.template.name),
                "reference": AuditValue(pull.reference), "digest": AuditValue(pull.digest),
                "downloaded": AuditValue(pull.downloadedBytes),
            ]
        }
    }

    private static func image(_ reference: RegistryReference, credential: RegistryCredential?) -> Detail {
        var detail: Detail = ["reference": AuditValue(reference.description)]
        if let credential {
            detail["user"] = AuditValue(credential.isIdentityToken ? "identity token" : credential.username)
        }
        return detail
    }

    private static func firmwareUpdate(_ update: FirmwareUpdateResult) -> Detail {
        var detail: Detail = ["to": AuditValue(update.to.version), "updated": AuditValue(update.updated)]
        if let from = update.from {
            detail["from"] = AuditValue(from.version)
        }
        if let snapshot = update.snapshot {
            detail["snapshot"] = AuditValue(snapshot.id.uuidString)
        }
        if let bitLocker = update.bitLocker {
            detail["bitLocker"] = AuditValue(bitLocker.encodedCase.rawValue)
        }
        return detail
    }

    private static func macOSUpdate(_ update: MacOSUpdateResult) -> Detail {
        var detail: Detail = ["from": AuditValue(update.version.description)]
        if let snapshot = update.snapshot {
            detail["snapshot"] = AuditValue(snapshot.id.uuidString)
        }
        if let offered = update.update?.version {
            detail["offered"] = AuditValue(offered.description)
        }
        if let outcome = update.outcome {
            detail["outcome"] = AuditValue(outcome.encodedCase.rawValue)
        }
        if case .updated(let to)? = update.outcome {
            detail["to"] = AuditValue(to.description)
        }
        return detail
    }

    private static func process(_ state: GuestProcessState) -> Detail {
        var detail: Detail = [:]
        if let code = state.exitCode {
            detail["exitCode"] = AuditValue(code)
        }
        if let signal = state.signal {
            detail["signal"] = AuditValue(signal)
        }
        if state.timedOut {
            detail["timedOut"] = true
        }
        return detail
    }

    private static func transferResult(_ result: TransferResult) -> Detail {
        var detail: Detail = [
            "destination": AuditValue(result.destination), "bytes": AuditValue(result.bytes),
            "files": AuditValue(result.files), "verification": AuditValue(result.verification.status.rawValue),
        ]
        if let sha256 = result.sha256 {
            detail["sha256"] = AuditValue(sha256)
        }
        return detail
    }

    // A guest request by what it names: bytes for what it carries, never the bytes themselves.
    public static func guest(_ request: GuestRequest) -> Detail {
        switch request {
        case .startProcess(let process, let id, _): exec(process).merging(["process": AuditValue(id)]) { _, new in new }
        case .writeInput(let process, let data, _, let closing, _):
            ["process": AuditValue(process), "bytes": AuditValue(data.count), "closing": AuditValue(closing)]
        case .readOutput(let process, let stream, _, _, _):
            ["process": AuditValue(process), "stream": AuditValue(stream.rawValue)]
        case .waitForProcess(let process, _), .releaseProcess(let process): ["process": AuditValue(process)]
        case .signalProcess(let process, let signal):
            ["process": AuditValue(process), "signal": AuditValue(signal.rawValue)]
        case .readFile(let path, let offset, let length): fileChunk(path: path, offset: offset, bytes: length)
        case .writeFile(let chunk):
            fileChunk(path: chunk.path, offset: chunk.offset, bytes: chunk.data.count).merging([
                "truncates": AuditValue(chunk.truncates)
            ]) { _, new in new }
        case .fileStatus(let path), .fileDigest(let path): ["path": AuditValue(path)]
        case .info, .sessionState, .clipboardState: [:]
        case .loginFocus(let wait): ["waitMs": AuditValue(Milliseconds(wait).count)]
        case .readClipboard(let part, _, let offset, let length):
            ["part": AuditValue(part.rawValue), "offset": AuditValue(offset), "bytes": AuditValue(length)]
        case .stageClipboard(_, let offset, let total, let data):
            ["offset": AuditValue(offset), "total": AuditValue(total), "bytes": AuditValue(data.count)]
        case .setClipboard(let set):
            [
                "textBytes": AuditValue(set.text?.length ?? 0), "imageBytes": AuditValue(set.png?.length ?? 0),
                "files": AuditValue(set.files?.count ?? 0),
            ]
        case .accessibilityTree(.tree(let tree, let mode)):
            ["scope": AuditValue(String(describing: tree.scope)), "mode": AuditValue(mode.rawValue)]
        case .accessibilityTree(.changes(let since, _)): ["since": AuditValue(since)]
        case .elementAction(let action):
            ["ref": AuditValue(action.ref), "action": AuditValue(String(describing: action.kind))]
                .merging(action.value.map { ["valueCharacters": AuditValue($0.count)] } ?? [:]) { _, new in new }
        }
    }

    public static func guestOp(_ request: GuestRequest) -> String {
        switch request {
        case .startProcess: "startProcess"
        case .writeInput: "writeInput"
        case .readOutput: "readOutput"
        case .waitForProcess: "waitForProcess"
        case .signalProcess: "signalProcess"
        case .releaseProcess: "releaseProcess"
        case .readFile: "readFile"
        case .writeFile: "writeFile"
        case .fileStatus: "fileStatus"
        case .fileDigest: "fileDigest"
        case .info: "guestInfo"
        case .sessionState: "sessionState"
        case .loginFocus: "loginFocus"
        case .clipboardState: "clipboardState"
        case .readClipboard: "readClipboard"
        case .stageClipboard: "stageClipboard"
        case .setClipboard: "setClipboard"
        case .accessibilityTree: "accessibilityTree"
        case .elementAction: "elementAction"
        }
    }
}
