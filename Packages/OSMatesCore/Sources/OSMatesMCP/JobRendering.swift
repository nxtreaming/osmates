import Foundation
import OSMatesApplication
import OSMatesDomain

// A finished job reads as the result of the tool that started it, whichever call asks for it. What the guest made in
// it is marked and bounded (ADR-0102).
extension VirtualMachineToolbox {
    func render(_ status: JobStatus) async throws -> MCPToolResult {
        switch status.state {
        case .running:
            return pending(status)
        case .cancelled:
            return MCPRecovery.result(
                ServiceError.jobCancelled(status.id).explanation,
                merging: ["job": .string(status.id.description), "state": "cancelled"],
                lead: "\(host: status.summary):")
        case .failed:
            return MCPRecovery.result(
                status.failure?.explanation ?? Explanation(problem: "It ended without a reason."),
                merging: ["job": .string(status.id.description), "state": "failed"],
                lead: "Job \(status.id) (\(host: status.summary)) failed:")
        case .succeeded:
            guard let result = status.result else { return pending(status) }
            var budget = GuestMarkup.Budget()
            switch result {
            case .process(let exit):
                return try await renderProcess(exit, of: status, budget: &budget)
            case .run(let run):
                return try await renderRun(run, of: status, budget: &budget)
            case .machine(let machine) where status.kind == .createMachine || status.kind == .resumeCreation:
                // The machine's state once its creation ended says what became of the start it asked for (ADR-0233).
                let start = await CreationStartReport.read(machine.id, in: service)
                var rendered = Self.created(machine, start: start)
                rendered.structuredContent = (rendered.structuredContent ?? [:]).merging(
                    ["job": .string(status.id.description)])
                return rendered
            default:
                // Every result names its job, a deletion's too (ADR-0130).
                var rendered = Self.render(result, of: status.machine)
                rendered.structuredContent = (rendered.structuredContent ?? [:]).merging(
                    ["job": .string(status.id.description)])
                return rendered
            }
        }
    }

    // The command ran whatever the guest's readiness, which a model reads first (ADR-0078); then the workspace's
    // report, before the guest's output can push it out of view (ADR-0102); the output; the patch with what is left.
    private func renderRun(_ run: RunResult, of status: JobStatus, budget: inout GuestMarkup.Budget) async throws
        -> MCPToolResult
    {
        var content: [MCPToolResult.Content] = []
        var fields: [String: JSONValue] = [
            "clone": .string(run.clone), "machine": .string(run.machine.description),
            "copiedOut": try JSONValue(encoding: run.copiedOut),
        ]
        if let readiness = run.readiness {
            if let warning = readiness.warning {
                content.append(.text(GuestData.text(warning, budget: &budget)))
            }
            let marked = try GuestData.json(readiness)
            fields["network"] = marked["network"]
            fields["clock"] = marked["clock"]
        }
        var report: (text: String, json: JSONValue)?
        if let diff = run.workspace {
            report = Self.report(diff, budget: &budget)
            content.append(.text(report?.text ?? ""))
        }
        let process = try await renderProcess(run.exit, of: status, budget: &budget)
        content += process.content
        if let diff = run.workspace, let report {
            let patch = Self.patch(diff, budget: &budget)
            content += patch.text.isEmpty ? [] : [.text(patch.text)]
            fields["workspace"] = Self.workspaceFields(diff, report: report.json, patch: patch)
        }
        let copies = run.copiedOut.map { "Copied \($0.bytes) bytes to \($0.destination). \($0.verification)" }
        let ran = "Ran in clone \(run.clone) (\(run.machine)), which is deleted."
        content.append(.text(([ran] + copies).joined(separator: "\n")))
        return MCPToolResult(content: content, structuredContent: process.structuredContent?.merging(.object(fields)))
    }

    // `start` is what became of the start the creation asked for; nil when it asked for none.
    static func created(_ configuration: MachineDetails, start: CreationStartReport?) -> MCPToolResult {
        let imported = configuration.imported
        let next = start.map { " " + GuestData.text($0.sentence(showing: "vm_info")) } ?? " Start it with vm_start."
        let ready =
            "\(configuration.name) is ready: \(configuration.cpuCount) CPUs, "
            + "\(configuration.memorySize >> 30) GiB memory, \(configuration.diskSize >> 30) GiB disk"
            + (configuration.tookTheImageSize ? ", the size of its disk image" : "") + "."
            + (imported.map { " " + $0.convertedLine } ?? "")
            + (imported?.raisedCPUCountLine.map { " " + $0 } ?? "") + next
        let staysBehind = imported.map { LeftBehind.listed($0.leftBehindLines) } ?? []
        return MCPToolResult(
            content: [.text(([ready] + staysBehind).joined(separator: "\n"))],
            structuredContent: (try? GuestData.json(configuration, marking: GuestFields.configuration)) ?? [:])
    }

    static func render(_ result: JobResult, of machine: String) -> MCPToolResult {
        switch result {
        case .machine(let configuration):
            return created(configuration, start: nil)
        case .deleted(let creation):
            return MCPToolResult(
                content: [
                    .text(
                        creation
                            ? "Stopped creating \(machine) and deleted what it had made."
                            : "Deleted \(machine) and its disk and snapshots.")
                ])
        case .started(let status, let guest, let readiness):
            var text: HostText = "\(host: status.name) is \(host: Self.state(of: status))."
            if let guest {
                text +=
                    " Its agent answers: \(guest: guest.operatingSystem), "
                    + (guest.addresses.isEmpty
                        ? "no addresses." : "\(host: guest.addresses.map(\.address).joined(separator: ", ")).")
            }
            if let readiness {
                if readiness.network.warns || readiness.network == .off {
                    text += " Network: \(host: readiness.network.description)."
                }
                if !readiness.clock.isSynced {
                    text += " Clock: \(readiness.clock)."
                }
            }
            var structured = (try? JSONValue(encoding: status)) ?? [:]
            if let guest, let encoded = try? GuestData.json(guest) {
                structured = structured.merging(["guest": encoded])
            }
            if let readiness, let encoded = try? GuestData.json(readiness) {
                structured = structured.merging(["readiness": encoded])
            }
            var quotes = GuestMarkup.Budget()
            var json = GuestMarkup.Budget()
            return MCPToolResult(
                content: [.text(GuestData.text(text, budget: &quotes))],
                structuredContent: GuestData.bounded(structured, budget: &json))
        case .suspended(let status):
            let saved = status.suspension.map { " Its memory was \($0.summary)." } ?? ""
            return MCPToolResult(
                content: [.text("Suspended \(status.name).\(saved) vm_start resumes it.")],
                structuredContent: (try? JSONValue(encoding: status)) ?? [:])
        case .snapshot(let snapshot):
            return MCPToolResult(
                content: [
                    .text(
                        "Took snapshot \"\(snapshot.name)\" of \(machine)"
                            + "\(snapshot.includesMemory ? " with its memory" : ""). Return to it with vm_revert."
                            + (snapshot.caveat.map { " \($0)" } ?? ""))
                ],
                structuredContent: (try? GuestData.json(snapshot, marking: GuestFields.snapshot)) ?? [:])
        case .reverted(let result):
            let saved =
                result.savedBefore.map {
                    " The machine as it was before is snapshot \"\($0.name)\" (\($0.id))."
                        + (result.notSavedBecause.map { " \($0)" } ?? "")
                } ?? result.notSavedBecause.map { " Nothing was saved first: \($0)" } ?? ""
            return MCPToolResult(
                content: [.text("Reverted \(result.status.name); it is \(result.status.state.rawValue).\(saved)")],
                structuredContent: (try? GuestData.json(
                    result, marking: GuestFields.under("savedBefore", GuestFields.snapshot)))
                    ?? [:])
        case .transfer(let transfer):
            return MCPRecovery.checked(
                MCPToolResult(
                    content: [
                        .text("Copied \(transfer.bytes) bytes to \(transfer.destination). \(transfer.verification)")
                    ],
                    structuredContent: (try? JSONValue(encoding: transfer)) ?? [:]),
                transfer.verification)
        case .clipboard(let copy):
            // The files' names are the guest's.
            var budget = GuestMarkup.Budget()
            let items = copy.paths.map { JSONValue.string(GuestMarkup.value($0)) }
            let listing = GuestMarkup.listing(
                copy.paths, jsonSizes: items.map(Self.jsonSize), source: .clipboardFiles, budget: &budget)
            return MCPToolResult(
                content: [.text("Copied \(copy.bytes) bytes through the clipboard to:\n" + listing.block)],
                structuredContent: [
                    "bytes": .number(Double(copy.bytes)),
                    "paths": GuestData.listing(Array(items.prefix(listing.shown))),
                    "listed": .number(Double(listing.shown)), "count": .number(Double(copy.paths.count)),
                ])
        case .process(let exit):
            return MCPToolResult(content: [.text("The program \(Self.ending(of: exit)).")])
        case .run(let run):
            return MCPToolResult(content: [.text("The program \(Self.ending(of: run.exit)).")])
        case .workspace(let record):
            var text =
                "Copied \(record.folder) into \(machine) as its workspace at \(record.guestPath): \(record.files) files, "
                + "\(record.bytes) bytes."
            if let reason = record.historyLeftOut {
                text += " Its .git has no history: \(reason)."
            }
            if !record.leftOut.isEmpty {
                text += " Left out: " + record.leftOut.map { "\($0.path) (\($0.reason))" }.joined(separator: ", ") + "."
            }
            text += " Take its changes with vm_workspace_diff."
            return MCPToolResult(content: [.text(text)], structuredContent: (try? JSONValue(encoding: record)) ?? [:])
        case .workspaceDiff(let diff):
            var budget = GuestMarkup.Budget()
            let report = report(diff, budget: &budget)
            let patch = patch(diff, budget: &budget)
            return MCPToolResult(
                content: [.text(report.text)] + (patch.text.isEmpty ? [] : [.text(patch.text)]),
                structuredContent: workspaceFields(diff, report: report.json, patch: patch))
        case .diskGrowth(let growth):
            return MCPToolResult(
                content: [.text(describe(growth, of: machine, info: "vm_info", events: "vm_events"))],
                structuredContent: (try? JSONValue(encoding: growth)) ?? [:])
        case .compaction(let compaction):
            return MCPToolResult(
                content: [
                    .text(
                        "Compacted the disk of \(machine): \(compaction.extentsBefore) pieces before, "
                            + "\(compaction.extentsAfter) after.")
                ],
                structuredContent: (try? JSONValue(encoding: compaction)) ?? [:])
        case .exported(let export):
            return MCPToolResult(
                content: [.text(export.line)], structuredContent: (try? JSONValue(encoding: export)) ?? [:])
        case .moved(let move):
            let line = "Moved \(move.machine) from \(move.from) to \(move.to)." + (move.note.map { " \($0)" } ?? "")
            return MCPToolResult(
                content: [.text(line)], structuredContent: (try? JSONValue(encoding: move)) ?? [:])
        // The person's job alone, which no agent's session sees; the title in it is the guest's words (ADR-0133).
        case .macOSUpdate(let update):
            return MCPToolResult(
                content: [.text(GuestData.text(update.text))],
                structuredContent: (try? JSONValue(encoding: update)) ?? [:])
        // The person's job alone, as macOS updates are (ADR-0172).
        case .firmwareUpdate(let update):
            return MCPToolResult(
                content: [.text(GuestData.text(update.text))],
                structuredContent: (try? JSONValue(encoding: update)) ?? [:])
        // The person's job alone, which no agent's session sees (ADR-0068).
        case .imageCacheMoved(let move):
            return MCPToolResult(
                content: [.text("The image cache is in \(move.status.folder).")],
                structuredContent: (try? JSONValue(encoding: move)) ?? [:])
        // The person's jobs alone, which no agent's session sees (ADR-0186).
        case .pushed(let push):
            return MCPToolResult(
                content: [.text(push.line)], structuredContent: (try? JSONValue(encoding: push)) ?? [:])
        case .pulled(let pull):
            return MCPToolResult(
                content: [.text(pull.line)], structuredContent: (try? JSONValue(encoding: pull)) ?? [:])
        }
    }

    static func jsonSize(_ value: JSONValue) -> Int {
        (try? JSONEncoder().encode(value).count) ?? 0
    }

    // MARK: - Workspaces (ADR-0082)

    // How many of each list of the report a result names; the report's file has them all.
    static let reportItems = 50

    // The counts outside marks, the guest's paths within `reportShare` of the budget, and the file that has the rest.
    static func report(_ diff: WorkspaceDiffResult, budget: inout GuestMarkup.Budget) -> (text: String, json: JSONValue)
    {
        let share = min(GuestMarkup.reportShare, budget.remaining)
        var quotes = GuestMarkup.Budget(share)
        var text = GuestData.text(describe(diff, items: reportItems), budget: &quotes)
        let report = diff.report
        let shown = reportItems
        var structured: [String: JSONValue] = [
            "added": .number(Double(report.added)), "modified": .number(Double(report.modified)),
            "deleted": .number(Double(report.deleted)), "scanned": .number(Double(report.scanned)),
            "returnPaths": .array(
                report.returnPaths.prefix(shown).map {
                    [
                        "path": GuestData.value($0.path), "group": .string($0.group.rawValue),
                        "change": .string($0.change.rawValue),
                    ]
                }),
            "links": .array(
                report.links.prefix(shown).map {
                    [
                        "path": GuestData.value($0.path), "target": GuestData.value($0.target),
                        "change": .string($0.change.rawValue),
                    ]
                }),
            "executables": .array(report.executables.prefix(shown).map(GuestData.value)),
            "leftOut": .array(
                report.leftOut.prefix(shown).map {
                    ["path": GuestData.value($0.path), "reason": GuestData.value($0.reason)]
                }),
            "collisions": .array(
                report.collisions.prefix(shown).map {
                    ["paths": .array($0.paths.map(GuestData.value)), "by": .string($0.by.rawValue)]
                }),
        ]
        var json = GuestMarkup.Budget(share)
        let bounded = GuestData.bounded(.object(structured), budget: &json)
        let isCut =
            text.contains("<\(GuestMarkup.tag)>\(GuestMarkup.ellipsis)</\(GuestMarkup.tag)>")
            || [
                report.returnPaths.count, report.links.count, report.executables.count, report.leftOut.count,
                report.collisions.count,
            ].contains { $0 > shown }
        if isCut {
            text += "\nSome paths are left out here; the report at \(diff.reportPath) has them all."
        }
        structured = bounded.objectValue ?? structured
        structured["cut"] = .bool(isCut)
        let used = max(share - quotes.remaining, share - json.remaining)
        _ = budget.charge(text: used, json: used)
        return (text, .object(structured))
    }

    // As much of the patch as the budget leaves, read from the file on the Mac; the file is exact.
    static func patch(_ diff: WorkspaceDiffResult, budget: inout GuestMarkup.Budget) -> GuestMarkup.Payload {
        let empty = GuestMarkup.Payload(text: "", value: "", encoding: nil, bytes: Int(diff.patchBytes), shown: 0)
        guard diff.patchBytes > 0, let handle = FileHandle(forReadingAtPath: diff.patchPath) else { return empty }
        let length = Int(min(diff.patchBytes, UInt64(budget.remaining)))
        let data = (try? handle.read(upToCount: length)) ?? Data()
        try? handle.close()
        return GuestMarkup.payload(
            data, source: .patch, totalBytes: Int(diff.patchBytes), isEnd: UInt64(data.count) >= diff.patchBytes,
            budget: &budget)
    }

    static func workspaceFields(_ diff: WorkspaceDiffResult, report: JSONValue, patch: GuestMarkup.Payload)
        -> JSONValue
    {
        [
            "patchPath": .string(diff.patchPath), "patchBytes": .number(Double(diff.patchBytes)),
            "reportPath": .string(diff.reportPath), "report": report, "patch": GuestData.payload(patch),
        ]
    }

    // The counts, then what can run on the Mac once applied, links, executables, what stayed out and collisions. The
    // guest named every path, target and reason, which stay guest pieces; `items` bounds each list.
    public static func describe(_ diff: WorkspaceDiffResult, items: Int = .max) -> HostText {
        let report = diff.report
        func listed<Item>(_ list: [Item], _ line: (Item) -> HostText) -> HostText {
            var text = list.prefix(items).map(line).joined(separator: ", ")
            if list.count > items {
                text += " and \(list.count - items) more"
            }
            return text
        }
        var lines: [HostText] = [
            "\(report.changes) changes (\(report.added) added, \(report.modified) modified, \(report.deleted) "
                + "deleted) in a patch of \(diff.patchBytes) bytes at \(host: diff.patchPath); the report is at "
                + "\(host: diff.reportPath)."
        ]
        if report.returnPaths.isEmpty {
            lines.append("No return paths changed.")
        } else {
            lines.append(
                "\(report.returnPaths.count) return path\(host: report.returnPaths.count == 1 ? "" : "s") changed, "
                    + "which can run something on this Mac once applied:")
            for group in ReturnPathGroup.allCases {
                let paths = report.returnPaths.filter { $0.group == group }
                guard !paths.isEmpty else { continue }
                lines.append(
                    "  \(host: group.rawValue): " + listed(paths) { "\(guest: $0.path) (\(host: $0.change.rawValue))" })
            }
        }
        if !report.links.isEmpty {
            lines.append("Links: " + listed(report.links) { "\(guest: $0.path) -> \(guest: $0.target)" } + ".")
        }
        if !report.executables.isEmpty {
            lines.append("Executables added or changed: " + listed(report.executables) { "\(guest: $0)" } + ".")
        }
        if !report.leftOut.isEmpty {
            lines.append(
                "Left out: " + listed(report.leftOut) { "\(guest: $0.path) (\(guest: clause($0.reason)))" }
                    + ".")
        }
        if !report.collisions.isEmpty {
            lines.append(
                "Names that are one file on this Mac's volumes: "
                    + listed(report.collisions) { collision in
                        collision.paths.map { "\(guest: $0)" }.joined(separator: " and ")
                            + " (by \(host: collision.by.rawValue))"
                    } + ".")
        }
        lines.append(
            "Apply it in the folder as it was pushed: git apply \(host: ShellWords.quoted(diff.patchPath))")
        return lines.joined(separator: "\n")
    }

    // MARK: - Programs

    // The exit, and as much of each stream as the budget and 16 KiB leave, stdout first; the rest stays with the job.
    private func renderProcess(_ exit: GuestProcessState, of status: JobStatus, budget: inout GuestMarkup.Budget)
        async throws -> MCPToolResult
    {
        let output = try await page(.standardOutput, of: status, budget: &budget)
        let errors = try await page(.standardError, of: status, budget: &budget)
        var text = "\(status.summary): it \(Self.ending(of: exit)). Verified: the guest agent reported how it ended."
        // Before the output, which a model reads as a network fault without it (ADR-0242).
        let refusals = await refusals(during: status)
        if !refusals.isEmpty {
            let listed = refusals.map(\.text).joined(separator: "; ")
            text += "\n" + GuestData.text("While it ran, " + listed + ". ") + Self.refusalWords
        }
        for page in [output, errors] where !page.text.isEmpty {
            text += "\n" + page.text
        }
        let rest = [(output, "stdout"), (errors, "stderr")].filter { $0.0.shown < $0.0.bytes }.map { page, stream in
            "job_output {\"job\": \"\(status.id)\", \"stream\": \"\(stream)\", \"offset\": \(page.shown)}"
        }
        if !rest.isEmpty {
            text += "\n(The output was cut; " + rest.joined(separator: " and ") + " read on.)"
        }
        var structured: [String: JSONValue] = [
            "job": .string(status.id.description), "stdout": GuestData.payload(output),
            "stderr": GuestData.payload(errors), "timedOut": .bool(exit.timedOut),
            "verification": ["status": "verified", "evidence": "The guest agent reported how it ended."],
        ]
        structured["exitCode"] = exit.exitCode.map { .number(Double($0)) }
        structured["signal"] = exit.signal.map { .number(Double($0)) }
        if !refusals.isEmpty {
            structured["egressRefused"] = .array(
                try refusals.map { try GuestData.json($0, marking: GuestFields.egressBlock) })
        }
        return MCPToolResult(content: [.text(text)], structuredContent: .object(structured))
    }

    // The filter records a destination's first refusal at once (ADR-0086 decision 16). Read across machines, which
    // leaves out the ones a session doesn't observe rather than asking the person for the scope (ADR-0242).
    private func refusals(during status: JobStatus) async -> [EgressBlock] {
        guard status.kind == .execute,
            let events = try? await service.events(after: nil, of: nil, waiting: .zero)
        else { return [] }
        let window = status.createdAt.addingTimeInterval(-1)...status.updatedAt.addingTimeInterval(1)
        return events.compactMap { event in
            guard event.name == status.machine || event.machine.description == status.machine,
                case .egressBlocked(let block) = event.kind, window.contains(event.date)
            else { return nil }
            return block
        }
    }

    private func page(_ stream: GuestOutputStream, of status: JobStatus, budget: inout GuestMarkup.Budget)
        async throws -> GuestMarkup.Payload
    {
        let total = status.output[stream] ?? 0
        guard total > 0 else { return GuestMarkup.payload(Data(), source: .stream(stream), budget: &budget) }
        let length = Int(min(total, UInt64(Self.inlineOutput)))
        let chunk = try await jobs.jobOutput(status.id, stream: stream, at: 0, length: length, waiting: .zero)
        return GuestMarkup.payload(
            chunk.data, source: .stream(stream), totalBytes: Int(total), isEnd: UInt64(chunk.data.count) >= total,
            cap: Self.inlineOutput, budget: &budget)
    }

    static func ending(of exit: GuestProcessState) -> String {
        if exit.timedOut {
            return "was killed when its time ran out"
        } else if let signal = exit.signal {
            return "ended with signal \(signal)"
        }
        return "exited with status \(exit.exitCode ?? -1)"
    }
}
