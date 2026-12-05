import Foundation
import OSMatesApplication
import OSMatesDomain
import os

// Every result carries what its text says as structured content too, which `osmates agent` prints; the server leaves it
// out of a result with an image (MCPToolResult.json), so the text beside the image says everything as well.
extension VirtualMachineToolbox {
    func display(of machine: VirtualMachineStatus) throws -> DisplaySpec {
        guard let display = machine.display else { throw ToolError("\(machine.name) has no display.") }
        return display
    }

    // The coordinates are of the size the display shows now, which a resize changes.
    func coordinateSpace(_ kind: CoordinateSpace.Kind, of machine: VirtualMachineStatus, display index: Int = 0)
        async throws -> CoordinateSpace
    {
        _ = try display(of: machine)
        return Self.coordinateSpace(kind, shown: try await service.displayState(of: machine.id, display: index))
    }

    // Displays count from 0; a Linux machine can have up to 4, and on Apple Virtualization that needs 3D
    // acceleration (ADR-0188, ADR-0226).
    static func displayIndex(_ arguments: [String: JSONValue], key: String = "display", default index: Int = 0) throws
        -> Int
    {
        guard let value = arguments[key] else { return index }
        guard let index = value.intValue, DisplaySpec.indices.contains(index) else {
            throw ToolError("\(key) must be a whole number from 0 to \(DisplaySpec.indices.upperBound - 1).")
        }
        return index
    }

    static func coordinateSpace(_ kind: CoordinateSpace.Kind, shown: DisplayState) -> CoordinateSpace {
        CoordinateSpace(kind, width: shown.width, height: shown.height)
    }

    func captureScreen(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let options = try ScreenshotOptions(arguments)
        let kind = try CoordinateSpace.Kind(arguments)
        let corners = try CoordinateSpace.corners(arguments)
        let index = try Self.displayIndex(arguments)
        let machine = try await machine(named: arguments)
        let space = try await coordinateSpace(kind, of: machine, display: index)
        let region = try corners.map(space.displayRegion)
        let shot = try await service.screenshot(of: machine.id, display: index)
        return try screenshotResult(shot, of: machine, options: options, region: region)
    }

    func screenshotResult(
        _ shot: Screenshot, of machine: VirtualMachineStatus, options: ScreenshotOptions, region: DisplayRegion?
    ) throws -> MCPToolResult {
        let encoded = try ScreenshotEncoding.encode(
            shot, maxLongEdge: options.maxLongEdge, format: options.format, region: region)
        let scale = Double(region?.width ?? shot.width) / Double(encoded.width)
        let scaleText = String(format: "%.4g", scale)
        let shown = shot.display.map { "display \($0) of \(machine.name)" } ?? machine.name
        var text =
            "Screenshot of \(shown)\(shot.frame.map { ", frame_id \($0)" } ?? ""): \(encoded.width) x "
            + "\(encoded.height) pixels; display \(shot.width) x \(shot.height); display pixels per screenshot pixel: "
            + "\(scaleText)."
        var fields: [String: JSONValue] = [
            "width": .number(Double(encoded.width)), "height": .number(Double(encoded.height)),
            "displayWidth": .number(Double(shot.width)), "displayHeight": .number(Double(shot.height)),
            "scale": .number((scale * 10_000).rounded() / 10_000), "format": .string(options.format.rawValue),
        ]
        if let frame = shot.frame {
            fields["frameId"] = .string(frame.description)
        }
        if let display = shot.display {
            fields["display"] = .number(Double(display))
        }
        if let region {
            text +=
                " It zooms into display pixels (\(region.x), \(region.y)) to (\(region.x + region.width), "
                + "\(region.y + region.height)): its pixel (px, py) is display (\(region.x) + px * \(scaleText), "
                + "\(region.y) + py * \(scaleText))."
            fields["region"] = .array(
                [region.x, region.y, region.x + region.width, region.y + region.height].map { .number(Double($0)) })
        } else if scale != 1 {
            text += " To click from it, pass coordinate_space \"screenshot\" and screenshot_width \(encoded.width)."
        }
        return MCPToolResult(
            content: [.image(encoded.data, mimeType: options.format.mimeType), .text(text)],
            structuredContent: .object(fields))
    }

    func waitForScreen(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let seconds = arguments["timeout_seconds"]?.intValue ?? 10
        guard (0...Self.maximumWait).contains(seconds) else {
            throw ToolError("timeout_seconds must be between 0 and \(Self.maximumWait).")
        }
        let options = try ScreenshotOptions(arguments)
        let sinceFrame = try Self.frameID(arguments, "since_frame", "a frame_id from an earlier result")
        let index = try Self.displayIndex(arguments)
        let machine = try await machine(named: arguments)
        let condition: DisplayCondition
        switch arguments["until"]?.stringValue ?? "changed" {
        case "changed":
            if let sinceFrame {
                condition = .changed(since: sinceFrame)
            } else {
                condition = .changed(since: try await service.displayState(of: machine.id, display: index).frame)
            }
        case "stable":
            let quiet = arguments["quiet_ms"]?.intValue ?? 500
            guard (50...10_000).contains(quiet) else { throw ToolError("quiet_ms must be between 50 and 10000.") }
            condition = .stable(quiet: .milliseconds(quiet))
        default:
            throw ToolError("until must be changed or stable.")
        }
        let wait = try await service.waitForDisplay(
            of: machine.id, display: index, until: condition, timeout: .seconds(seconds))
        let outcome =
            switch (condition, wait.isSatisfied, wait.state.undrawn) {
            case (.changed, true, _): "The screen changed: it is at frame_id \(wait.state.frame)."
            case (.stable, true, _): "The screen is still at frame_id \(wait.state.frame)."
            case (_, false, let undrawn?): "OSMates cannot see the screen: \(undrawn)"
            case (.changed, false, nil):
                "The screen did not change within \(seconds) seconds (frame_id \(wait.state.frame))."
            case (.stable, false, nil):
                "The screen kept changing for \(seconds) seconds (frame_id \(wait.state.frame))."
            }
        guard arguments["screenshot"]?.boolValue ?? true else {
            return MCPToolResult(
                content: [.text(outcome)],
                structuredContent: [
                    "frameId": .string(wait.state.frame.description), "satisfied": .bool(wait.isSatisfied),
                ])
        }
        let shot = try await screenshotResult(
            service.screenshot(of: machine.id, display: index), of: machine, options: options, region: nil)
        return MCPToolResult(
            content: [.text(outcome)] + shot.content,
            structuredContent: [
                "frameId": .string(wait.state.frame.description), "satisfied": .bool(wait.isSatisfied),
                "screenshot": shot.structuredContent ?? [:],
            ])
    }

    func readScreen(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let kind = try CoordinateSpace.Kind(arguments)
        let corners = try CoordinateSpace.corners(arguments)
        let minimum = arguments["min_confidence"]?.numberValue ?? 0.3
        let index = try Self.displayIndex(arguments)
        let machine = try await machine(named: arguments)
        _ = try display(of: machine)
        let shot = try await service.screenshot(of: machine.id, display: index)
        let space = CoordinateSpace(kind, width: shot.width, height: shot.height)
        let region = try corners.map(space.displayRegion)
        let lines = try await recognizer.recognizeText(in: shot.png).filter { line in
            guard line.confidence >= minimum else { return false }
            guard let region else { return true }
            return line.x >= region.x && line.y >= region.y && line.x + line.width <= region.x + region.width
                && line.y + line.height <= region.y + region.height
        }
        let boxes = lines.map { line -> (ScreenText, [Int]) in
            let start = space.coordinates(of: DisplayPoint(x: line.x, y: line.y))
            let end = space.coordinates(of: DisplayPoint(x: line.x + line.width, y: line.y + line.height))
            return (line, [start.x, start.y, end.x, end.y])
        }
        // The screen is the guest's: each line and its object are charged, until the budget (ADR-0102).
        let listing = boxes.map { line, box in
            "\(line.text)  [\(box.map(String.init).joined(separator: ", "))]"
        }
        let items: [JSONValue] = boxes.map { line, box in
            [
                "text": .string(GuestMarkup.value(line.text)), "confidence": .number(line.confidence),
                "box": .array(box.map { .number(Double($0)) }),
            ]
        }
        var budget = GuestMarkup.Budget()
        let block = GuestMarkup.listing(
            listing, jsonSizes: items.map(Self.jsonSize), source: .screenText, budget: &budget)
        let isCut = block.shown < listing.count
        // What is not known, or not so, is left out: no structured content holds null (ADR-0130).
        var fields: [String: JSONValue] = [
            "coordinateSpace": .string(space.name), "lines": GuestData.listing(Array(items.prefix(block.shown))),
        ]
        if let frame = shot.frame {
            fields["frameId"] = .string(frame.description)
        }
        if let display = shot.display {
            fields["display"] = .number(Double(display))
        }
        if isCut {
            fields["truncated"] = "budget"
        }
        let screen = shot.display.map { "display \($0)" } ?? "screen"
        return MCPToolResult(
            content: [
                .text(
                    "Text on \(machine.name)'s \(screen)\(shot.frame.map { " at frame_id \($0)" } ?? ""), with boxes "
                        + "[x0, y0, x1, y1] in \(space.name) coordinates:\n"
                        + (listing.isEmpty ? "(none found)" : block.block)
                        + (isCut
                            ? "\nStopped at \(GuestMarkup.resultBudget >> 10) KiB of text after \(block.shown) of "
                                + "\(listing.count) lines; pass a region to read the rest." : ""))
            ],
            structuredContent: .object(fields))
    }

    // Runs the actions in order and stops at the first that fails, as the computer-use tools do. Every action is read
    // and the call's typing counted first, so that one malformed or over the bound performs none (ADR-0066). Each
    // input names the frame its coordinates come from: the caller's, or the call's own display read, which a resize
    // during the call leaves (ADR-0108).
    func performActions(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        guard let actions = arguments["actions"]?.arrayValue, !actions.isEmpty else {
            throw ToolError("actions must be a non-empty array.")
        }
        let frame = try Self.frameID(arguments, "frame_id", "a frame_id from a screenshot")
        let kind = try CoordinateSpace.Kind(arguments)
        let options = try ScreenshotOptions(arguments)
        // The call's display, which its frame, screenshot_after and an action without its own are of (ADR-0226).
        let display = try Self.displayIndex(arguments)
        let displays: [(display: Int, end: Int)]
        do {
            displays = try actions.map { action in
                let start = try Self.displayIndex(action.objectValue ?? [:], default: display)
                return (start, try Self.displayIndex(action.objectValue ?? [:], key: "to_display", default: start))
            }
        } catch {
            return Self.notPerformed(index: 0, of: actions.count, error)
        }
        // A frame is of one display: a call that names one keeps its actions there, a drag's end aside.
        if frame != nil, let other = displays.firstIndex(where: { $0.display != display }) {
            return Self.notPerformed(
                index: other, of: actions.count,
                ToolError(
                    "frame_id is of display \(display), and this action is on display \(displays[other].display); send "
                        + "it in a call of its own, or without frame_id."))
        }
        let machine = try await signposted("lookup") { try await self.machine(named: arguments) }
        _ = try self.display(of: machine)
        var states: [Int: DisplayState] = [:]
        for index in Set([display] + displays.flatMap { [$0.display, $0.end] }).sorted() {
            states[index] = try await signposted("display") {
                try await service.displayState(of: machine.id, display: index)
            }
        }
        guard let shown = states[display] else { throw ToolError("display \(display) has no state.") }
        let pinned = frame ?? shown.frame
        let names = actions.map { $0["action"]?.stringValue ?? "" }
        if let index = names.firstIndex(where: InputVocabulary.displayActions.contains) {
            do {
                try shown.check(pointerFrom: pinned)
            } catch InputError.frameOutdated(let frame, let width, let height, let isResizing) {
                let refusal = ServiceError.frameOutdated(
                    machine: machine.name, frame: frame, width: width, height: height, isResizing: isResizing)
                return MCPRecovery.result(
                    refusal.explanation, lead: "Action \(index + 1) of \(actions.count) failed:",
                    trail: "Nothing was performed.")
            }
        }
        let space = Self.coordinateSpace(kind, shown: shown)
        let spaces = states.mapValues { Self.coordinateSpace(kind, shown: $0) }
        let isMac =
            actions.contains { $0["action"]?.stringValue == "type_text_at" }
            ? (try? await service.info(of: machine.name).configuration?.operatingSystem) == .macOS : false
        var steps: [[InputStep]] = []
        for (index, action) in actions.enumerated() {
            do {
                let (start, end) = displays[index]
                let actionSteps = try InputVocabulary.steps(
                    for: action, in: spaces[start] ?? space, endSpace: spaces[end], isMac: isMac)
                steps.append(actionSteps.map { $0.on(start, end: end) })
            } catch {
                return Self.notPerformed(index: index, of: actions.count, error)
            }
        }
        do {
            try InputAction.validateTyping(steps.flatMap { $0.flatMap(\.inputActions) })
        } catch {
            return Self.notPerformed(index: 0, of: actions.count, error)
        }
        var output = StepOutput()
        var inputs = 0
        for (index, actionSteps) in steps.enumerated() {
            do {
                let start = displays[index].display
                for step in actionSteps {
                    try Task.checkCancellation()
                    if step.isInput { inputs += 1 }
                    output.add(
                        try await run(
                            step, on: machine, space: spaces[start] ?? space, display: start, options: options,
                            frame: start == display ? pinned : nil))
                }
            } catch {
                let lead = "Action \(index + 1) of \(actions.count) failed:"
                let rest =
                    index + 1 < actions.count
                    ? "Actions \(index + 2) to \(actions.count): Not executed: an earlier computer action in this turn "
                        + "failed." : nil
                var result = MCPRecovery.result(
                    Self.explanation(of: error), lead: HostText(host: lead), trail: rest.map { HostText(host: $0) })
                result.content += output.content
                return result
            }
        }
        var text = "Performed \(actions.count) action(s) on \(machine.name)."
        var fields: [String: JSONValue] = ["performed": .number(Double(actions.count))]
        if inputs > 0 {
            let verification = await verifyChange(of: machine, since: shown.frame, display: display)
            text += " \(verification)"
            fields["verification"] = try JSONValue(encoding: verification)
        }
        if arguments["screenshot_after"]?.boolValue == true {
            output.add(
                StepOutput(
                    try screenshotResult(
                        try await service.screenshot(of: machine.id, display: display), of: machine,
                        options: options, region: nil)))
        }
        if let cursor = output.cursor {
            fields["cursor"] = ["x": .number(Double(cursor.x)), "y": .number(Double(cursor.y))]
        }
        if !output.screenshots.isEmpty {
            fields["screenshots"] = .array(output.screenshots)
        }
        return MCPToolResult(content: [.text(text)] + output.content, structuredContent: .object(fields))
    }

    private func signposted<Value>(
        _ phase: StaticString, _ names: String? = nil, _ body: () async throws -> Value
    ) async rethrows -> Value {
        let id = inputPathSignposter.makeSignpostID()
        let interval =
            if let names {
                inputPathSignposter.beginInterval(phase, id: id, "\(names, privacy: .public)")
            } else {
                inputPathSignposter.beginInterval(phase, id: id)
            }
        defer { inputPathSignposter.endInterval(phase, interval) }
        return try await body()
    }

    private static func notPerformed(index: Int, of count: Int, _ error: any Error) -> MCPToolResult {
        MCPRecovery.result(
            explanation(of: error), lead: "Action \(index + 1) of \(count) failed:", trail: "Nothing was performed.")
    }

    // `frame` is the call's display's, nil for an action on another display, which its own state checks (ADR-0226).
    private func run(
        _ step: InputStep, on machine: VirtualMachineStatus, space: CoordinateSpace, display: Int,
        options: ScreenshotOptions, frame: FrameID?
    ) async throws -> StepOutput {
        var interval: OSSignpostIntervalState?
        if step.isInput {
            interval = inputPathSignposter.beginInterval(
                "step", id: inputPathSignposter.makeSignpostID(), "\(step.inputActions.caseNames, privacy: .public)")
        }
        defer {
            if let interval { inputPathSignposter.endInterval("step", interval) }
        }
        switch step {
        case .perform(let actions):
            try await service.perform(actions, on: machine.id, frame: frame)
        case .hold(let keys, let duration):
            var interruption: (any Error)?
            do {
                try await service.perform(keys.map(InputAction.keyDown), on: machine.id, frame: frame)
                try await holdClock.sleep(for: duration)
            } catch {
                interruption = error
            }
            // A key-down that failed or was cancelled may still have reached the guest, which would hold the keys. The
            // release runs apart from the call, which a cancel ends, as when its client goes away.
            let (service, id) = (service, machine.id)
            let release = Task {
                try await service.perform(keys.reversed().map(InputAction.keyUp), on: id, frame: frame)
            }
            if let interruption {
                _ = await release.result
                throw interruption
            }
            try await release.value
        case .wait(let duration):
            try await Task.sleep(for: duration)
        case .atPointer(let action):
            guard let pointer = try await service.displayState(of: machine.id, display: display).pointer else {
                throw ToolError("The pointer has not been placed yet; give the action a coordinate.")
            }
            try await service.perform([action.action(at: pointer)], on: machine.id, frame: frame)
        case .cursorPosition:
            guard let pointer = try await service.displayState(of: machine.id, display: display).pointer else {
                return StepOutput(content: [.text("The pointer has not been placed yet.")])
            }
            let position = space.coordinates(of: pointer)
            return StepOutput(content: [.text("X=\(position.x), Y=\(position.y)")], cursor: position)
        case .screenshot(let region):
            let shot = try await service.screenshot(of: machine.id, display: display)
            // A zoom's region was read against its display.
            if region != nil, let frame, shot.frame?.epoch != frame.epoch {
                throw ServiceError.frameOutdated(
                    machine: machine.name, frame: frame, width: shot.width, height: shot.height, isResizing: false)
            }
            return StepOutput(try screenshotResult(shot, of: machine, options: options, region: region))
        }
        return StepOutput()
    }

    // A display macOS draws nothing of cannot show a change, which says so (ADR-0071).
    func verifyChange(of machine: VirtualMachineStatus, since frame: FrameID, display: Int = 0) async -> Verification {
        let wait = await signposted("verify") {
            try? await service.waitForDisplay(
                of: machine.id, display: display, until: .changed(since: frame), timeout: Self.inputSettle)
        }
        if let wait, wait.isSatisfied {
            return Verification(.verified, "The screen changed: frame_id \(frame) to \(wait.state.frame).")
        }
        if let undrawn = wait?.state.undrawn {
            return Verification(
                .unverified, "The input was sent; OSMates cannot see the screen to check it: \(undrawn)")
        }
        return Verification(.unverified, "The input was delivered; the screen did not change within a second.")
    }

    func typeText(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let machine = try await signposted("lookup") { try await self.machine(named: arguments) }
        _ = try display(of: machine)
        let text = try Self.string(arguments, "text")
        let submit: [InputAction] = arguments["submit"]?.boolValue == true ? [.press(Keystroke(.return))] : []
        let entry: InputAction
        switch arguments["method"]?.stringValue ?? "auto" {
        case "auto": entry = InputAction.typedOrPasted(text, then: submit)
        case "keys": entry = .type(text)
        case "paste": entry = .paste(text)
        default: throw ToolError("method must be auto, keys or paste.")
        }
        let actions = [entry] + submit
        do {
            try InputAction.validateTyping(actions)
        } catch {
            throw ToolError(String(describing: error))
        }
        var method = if case .type = entry { "keys" } else { "paste" }
        let before = try await signposted("display") { try await service.displayState(of: machine.id).frame }
        do {
            try await signposted("step", actions.caseNames) { try await service.perform(actions, on: machine.id) }
        } catch ServiceError.notTypeable where arguments["method"]?.stringValue ?? "auto" == "auto" {
            // Nothing was typed: the guest's layout cannot type it, so it goes through the clipboard (ADR-0115).
            let pasted = [InputAction.paste(text)] + submit
            try await signposted("step", pasted.caseNames) { try await service.perform(pasted, on: machine.id) }
            method = "paste"
        }
        let verification = await verifyChange(of: machine, since: before)
        let how =
            method == "keys"
            ? "Typed \(text.count) characters as keystrokes on the guest's keyboard layout."
            : "Pasted \(text.count) characters through the guest's clipboard."
        return MCPToolResult(
            content: [.text("\(how) \(verification)")],
            structuredContent: [
                "method": .string(method), "verification": try JSONValue(encoding: verification),
            ])
    }
}

// What input_actions' steps add to its result: their content, the last cursor position read, and each screenshot's
// fields, in order.
struct StepOutput {
    var content: [MCPToolResult.Content] = []
    // In the call's coordinate space.
    var cursor: (x: Int, y: Int)?
    var screenshots: [JSONValue] = []

    init(content: [MCPToolResult.Content] = [], cursor: (x: Int, y: Int)? = nil) {
        self.content = content
        self.cursor = cursor
    }

    init(_ screenshot: MCPToolResult) {
        content = screenshot.content
        screenshots = screenshot.structuredContent.map { [$0] } ?? []
    }

    mutating func add(_ other: StepOutput) {
        content += other.content
        cursor = other.cursor ?? cursor
        screenshots += other.screenshots
    }
}

struct ScreenshotOptions {
    let maxLongEdge: Int
    let format: ScreenshotEncoding.Format

    init(_ arguments: [String: JSONValue], format standard: ScreenshotEncoding.Format = .jpeg) throws {
        let edges = VirtualMachineToolbox.longEdges
        maxLongEdge = arguments["max_long_edge"]?.intValue ?? VirtualMachineToolbox.defaultLongEdge
        guard edges.contains(maxLongEdge) else {
            throw ToolError("max_long_edge must be between \(edges.lowerBound) and \(edges.upperBound).")
        }
        guard let format = ScreenshotEncoding.Format(rawValue: arguments["format"]?.stringValue ?? standard.rawValue)
        else { throw ToolError("format must be jpeg or png.") }
        self.format = format
    }
}
