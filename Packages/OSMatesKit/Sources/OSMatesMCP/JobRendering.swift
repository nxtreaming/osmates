import Foundation
import OSMatesApplication
import OSMatesDomain

// A finished job reads as the result of the tool that started it, whichever call asks for it.
extension VirtualMachineToolbox {
    func render(_ status: JobStatus) async throws -> MCPToolResult {
        switch status.state {
        case .running:
            return pending(status)
        case .cancelled:
            return MCPToolResult(
                content: [.text("Job \(status.id) (\(status.summary)) was cancelled.")],
                structuredContent: ["job": .string(status.id.description), "state": "cancelled"], isError: true)
        case .failed:
            var reason = status.failure?.description ?? ""
            if status.kind == .startMachine, status.failure?.networkProblem != nil {
                reason += " Start it once without a network with vm_start network: false."
            }
            return MCPToolResult(
                content: [.text("Job \(status.id) (\(status.summary)) failed: \(reason)")],
                structuredContent: [
                    "job": .string(status.id.description), "state": "failed", "error": .string(reason),
                ],
                isError: true)
        case .succeeded:
            guard let result = status.result else { return pending(status) }
            switch result {
            case .process(let exit):
                return try await renderProcess(exit, of: status)
            case .run(let run):
                var rendered = try await renderProcess(run.exit, of: status)
                let copies = run.copiedOut.map { "Copied \($0.bytes) bytes to \($0.destination). \($0.verification)" }
                rendered.content.append(
                    .text(([" Ran in clone \(run.clone), which is deleted."] + copies).joined(separator: "\n")))
                // The command ran anyway; a model reads the first line first (ADR-0078).
                if let warning = run.readiness?.warning {
                    rendered.content.insert(.text(warning), at: 0)
                }
                var fields: [String: JSONValue] = [
                    "clone": .string(run.clone), "copied_out": try JSONValue(encoding: run.copiedOut),
                ]
                if let readiness = run.readiness {
                    fields["network"] = try JSONValue(encoding: readiness.network)
                    fields["clock"] = try JSONValue(encoding: readiness.clock)
                }
                rendered.structuredContent = rendered.structuredContent?.merging(.object(fields))
                return rendered
            default:
                var rendered = Self.render(result, of: status.machine)
                rendered.structuredContent = rendered.structuredContent?.merging(["job": .string(status.id.description)]
                )
                return rendered
            }
        }
    }

    static func render(_ result: JobResult, of machine: String) -> MCPToolResult {
        switch result {
        case .machine(let configuration):
            return MCPToolResult(
                content: [
                    .text(
                        "\(configuration.name) is ready: \(configuration.cpuCount) CPUs, "
                            + "\(configuration.memorySize >> 30) GiB memory, \(configuration.diskSize >> 30) GiB disk. "
                            + "Start it with vm_start.")
                ],
                structuredContent: (try? JSONValue(encoding: configuration)) ?? [:])
        case .deleted(let creation):
            return MCPToolResult(
                content: [
                    .text(
                        creation
                            ? "Stopped creating \(machine) and deleted what it had made."
                            : "Deleted \(machine) and its disk and snapshots.")
                ])
        case .started(let status, let guest, let readiness):
            var text = "\(status.name) is \(Self.state(of: status))."
            if let guest {
                text +=
                    " Its agent answers: \(guest.operatingSystem), "
                    + (guest.addresses.isEmpty
                        ? "no addresses." : guest.addresses.map(\.address).joined(separator: ", ") + ".")
            }
            if let readiness {
                if readiness.network.warns || readiness.network == .off {
                    text += " Network: \(readiness.network)."
                }
                if !readiness.clock.isSynced {
                    text += " Clock: \(readiness.clock)."
                }
            }
            var structured = (try? JSONValue(encoding: status)) ?? [:]
            if let guest, let encoded = try? JSONValue(encoding: guest) {
                structured = structured.merging(["guest": encoded])
            }
            if let readiness, let encoded = try? JSONValue(encoding: readiness) {
                structured = structured.merging(["readiness": encoded])
            }
            return MCPToolResult(content: [.text(text)], structuredContent: structured)
        case .snapshot(let snapshot):
            return MCPToolResult(
                content: [
                    .text(
                        "Took snapshot \"\(snapshot.name)\" of \(machine)"
                            + "\(snapshot.includesMemory ? " with its memory" : ""). Return to it with vm_revert."
                            + (snapshot.caveat.map { " \($0)" } ?? ""))
                ],
                structuredContent: (try? JSONValue(encoding: snapshot)) ?? [:])
        case .reverted(let result):
            let saved =
                result.savedBefore.map {
                    " The machine as it was before is snapshot \"\($0.name)\" (\($0.id))."
                } ?? result.notSavedBecause.map { " Nothing was saved first: \($0)" } ?? ""
            return MCPToolResult(
                content: [.text("Reverted \(result.status.name); it is \(result.status.state.rawValue).\(saved)")],
                structuredContent: (try? JSONValue(encoding: result)) ?? [:])
        case .transfer(let transfer):
            return MCPToolResult(
                content: [.text("Copied \(transfer.bytes) bytes to \(transfer.destination). \(transfer.verification)")],
                structuredContent: (try? JSONValue(encoding: transfer)) ?? [:],
                isError: transfer.verification.status == .failed)
        case .clipboard(let copy):
            return MCPToolResult(
                content: [
                    .text("Copied \(copy.bytes) bytes through the clipboard to:\n" + copy.paths.joined(separator: "\n"))
                ],
                structuredContent: (try? JSONValue(encoding: copy)) ?? [:])
        case .process(let exit):
            return MCPToolResult(content: [.text("The program \(Self.ending(of: exit)).")])
        case .run(let run):
            return MCPToolResult(content: [.text("The program \(Self.ending(of: run.exit)).")])
        case .compaction(let compaction):
            return MCPToolResult(
                content: [
                    .text(
                        "Compacted the disk of \(machine): \(compaction.extentsBefore) pieces before, "
                            + "\(compaction.extentsAfter) after.")
                ],
                structuredContent: (try? JSONValue(encoding: compaction)) ?? [:])
        }
    }

    // The exit, and as much of the output as fits in a result; the rest stays with the job.
    private func renderProcess(_ exit: GuestProcessState, of status: JobStatus) async throws -> MCPToolResult {
        let output = try await inline(.standardOutput, of: status)
        let errors = try await inline(.standardError, of: status)
        var text = "\(status.summary): it \(Self.ending(of: exit)). Verified: the guest agent reported how it ended."
        if !output.text.isEmpty { text += "\nstdout:\n" + output.text }
        if !errors.text.isEmpty { text += "\nstderr:\n" + errors.text }
        if output.isCut || errors.isCut {
            text +=
                "\n(Output was cut at \(Self.inlineOutput / 1024) KiB per stream; job_output {\"job\": "
                + "\"\(status.id)\", \"offset\": \(Self.inlineOutput)} reads the rest.)"
        }
        var structured: [String: JSONValue] = [
            "job": .string(status.id.description), "stdout": .string(output.text), "stderr": .string(errors.text),
            "timed_out": .bool(exit.timedOut), "stdout_truncated": .bool(output.isCut),
            "stderr_truncated": .bool(errors.isCut),
            "verification": ["status": "verified", "evidence": "The guest agent reported how it ended."],
        ]
        structured["exit_code"] = exit.exitCode.map { .number(Double($0)) } ?? .null
        structured["signal"] = exit.signal.map { .number(Double($0)) } ?? .null
        return MCPToolResult(content: [.text(text)], structuredContent: .object(structured))
    }

    private func inline(_ stream: GuestOutputStream, of status: JobStatus) async throws -> (text: String, isCut: Bool) {
        let total = status.output[stream] ?? 0
        guard total > 0 else { return ("", false) }
        let chunk = try await jobs.jobOutput(
            status.id, stream: stream, at: 0, length: Int(min(total, UInt64(Self.inlineOutput))), waiting: .zero)
        return (String(decoding: chunk.data, as: UTF8.self), total > UInt64(Self.inlineOutput))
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
