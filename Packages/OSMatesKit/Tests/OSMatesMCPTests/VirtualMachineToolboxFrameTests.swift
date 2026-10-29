import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// input_actions names the frame its coordinates come from, and is refused once the display has shown another size, or
// is between two sizes, since (ADR-0108).
extension VirtualMachineToolboxTests {
    static let click: JSONValue = ["action": "left_click", "coordinate": [10, 10]]

    func frameID(_ result: JSONValue) throws -> FrameID {
        let text = text(result)
        return try #require(
            text.firstMatch(of: /frame_id ([0-9a-f]{8}-[0-9]+)/).flatMap { FrameID(String($0.output.1)) }, "\(text)")
    }

    func screenshotFrame() async throws -> FrameID {
        try frameID(try await harness.callTool("screen_capture", ["vm": "alpine"]))
    }

    func framed(_ actions: JSONValue, _ frame: FrameID) async throws -> JSONValue {
        try await act(actions, ["frame_id": .string(frame.description)])
    }

    @Test func aScreenshotsFrameGoesWithItsClick() async throws {
        try await startMachine()
        let frame = try await screenshotFrame()
        #expect(frame.epoch == FakeMachineControl.firstEpoch)

        let result = try await framed([Self.click], frame)

        #expect(result["isError"] != true, "\(text(result))")
        #expect(control.performedFrames == [frame])
        #expect(control.performed.count == 1)
    }

    @Test func aFrameOfAnotherSizeIsRefusedBeforeAnyInput() async throws {
        try await startMachine()
        let frame = try await screenshotFrame()
        control.showSize(width: 1280, height: 800)

        let result = try await framed([["action": "key", "text": "a"], Self.click], frame)

        #expect(result["isError"] == true)
        #expect(
            text(result)
                == "Action 2 of 2 failed: alpine's display is not as it was at frame \(frame): it has shown another "
                + "size since, or the machine started again. It shows 1280 x 800 now. Take a new screenshot and read "
                + "the coordinates from it. To see what alpine's display shows now, call screen_capture with "
                + "{\"vm\":\"alpine\"}. Nothing was performed.")
        let error = result["structuredContent"]?["error"]
        #expect(error?["code"] == "frameOutdated" && error?["kind"] == "wrongInput")
        let calls = error?["actions"]?.arrayValue?.first?["calls"]?.arrayValue
        #expect(calls?.first?["tool"] == "screen_capture")
        #expect(control.performed.isEmpty)
    }

    @Test func aStaleFrameIsRefusedBeforeTheRegionIsRead() async throws {
        try await startMachine()
        let frame = try await screenshotFrame()
        control.showSize(width: 640, height: 480)

        let result = try await framed([["action": "zoom", "region": [700, 500, 900, 700]]], frame)

        #expect(result["structuredContent"]?["error"]?["code"] == "frameOutdated", "\(text(result))")
    }

    // Without a frame_id the call holds to its display read: a size shown during the call fails its next zoom.
    @Test func aZoomAfterAResizeMidCallFails() async throws {
        try await startMachine()
        control.showSize(width: 1280, height: 800, afterInputs: 1)

        let result = try await act([["action": "key", "text": "a"], ["action": "zoom", "region": [0, 0, 64, 64]]])

        #expect(text(result).hasPrefix("Action 2 of 2 failed: alpine's display is not as it was"), "\(text(result))")
        #expect(result["structuredContent"]?["error"]?["code"] == "frameOutdated")
    }

    @Test func aResizingDisplayRefusesPointerActions() async throws {
        try await startMachine()
        let frame = try await screenshotFrame()
        control.beginResize()

        for result in [try await act([Self.click]), try await framed([Self.click], frame)] {
            #expect(
                text(result).hasPrefix(
                    "Action 1 of 1 failed: alpine's display is changing size, so points read from frame \(frame) "
                        + "may land elsewhere."), "\(text(result))")
            #expect(result["structuredContent"]?["error"]?["kind"] == "wrongInput")
        }
        let keys = try await framed([["action": "key", "text": "a"]], frame)
        #expect(keys["isError"] != true && control.performed == [.press(Keystroke(.a))], "\(text(keys))")

        control.endResize()
        let click = try await framed([Self.click], frame)
        #expect(click["isError"] != true && control.performed.count == 2, "a change back to the same size")
    }

    @Test func keysGoWithAnOldFrame() async throws {
        try await startMachine()
        let frame = try await screenshotFrame()
        control.showSize(width: 1280, height: 800)

        let result = try await framed([["action": "type", "text": "hi"]], frame)

        #expect(result["isError"] != true, "\(text(result))")
        #expect(control.performed == [.type("hi")])
    }

    @Test(arguments: [JSONValue.number(12), "abc", "5e0c9b21", "5e0c9b21-"])
    func aMalformedFrameIdFailsBeforeAnyRequest(_ frame: JSONValue) async throws {
        try await startMachine()
        let reads = control.displayStateReads

        let result = try await act([Self.click], ["frame_id": frame])

        #expect(text(result) == "frame_id must be a frame_id from a screenshot, such as 5e0c9b21-1287.")
        #expect(control.displayStateReads == reads && control.performed.isEmpty)
    }

    @Test func aSizeShownAfterStepOneFailsStepTwo() async throws {
        try await startMachine()
        control.showSize(width: 1280, height: 800, afterInputs: 1)

        let result = try await act([Self.click, Self.click, ["action": "key", "text": "a"]])

        #expect(text(result).hasPrefix("Action 2 of 3 failed: alpine's display is not as it was"), "\(text(result))")
        #expect(
            text(result).hasSuffix("Actions 3 to 3: Not executed: an earlier computer action in this turn failed."))
        #expect(result["structuredContent"]?["error"]?["code"] == "frameOutdated")
        #expect(control.performed.count == 1)
    }

    @Test func withoutAFrameIdEachInputCarriesTheCallsOwnRead() async throws {
        try await startMachine()
        let frame = control.frame

        let result = try await act([["action": "key", "text": "a"], Self.click])

        #expect(result["isError"] != true, "\(text(result))")
        #expect(control.performedFrames == [frame, frame])
    }

    @Test func aWaitSinceAnotherEpochEndsAtOnce() async throws {
        try await startMachine()
        let frame = try await screenshotFrame()
        control.showSize(width: 1280, height: 800)

        let result = try await harness.callTool(
            "screen_wait",
            ["vm": "alpine", "since_frame": .string(frame.description), "screenshot": false, "timeout_seconds": 5])

        #expect(result["structuredContent"]?["satisfied"] == true)
        #expect(result["structuredContent"]?["frame_id"] == .string(control.frame.description))
    }

    @Test func anIntegerSinceFrameNamesTheFormat() async throws {
        try await startMachine()

        let result = try await harness.callTool("screen_wait", ["vm": "alpine", "since_frame": 3, "screenshot": false])

        #expect(text(result) == "since_frame must be a frame_id from an earlier result, such as 5e0c9b21-1287.")
    }

    @Test func structuredFrameIdsAreStrings() async throws {
        try await startMachine()

        let read = try await harness.callTool("screen_text", ["vm": "alpine"])

        #expect(read["structuredContent"]?["frame_id"] == .string(control.frame.description))
    }
}
