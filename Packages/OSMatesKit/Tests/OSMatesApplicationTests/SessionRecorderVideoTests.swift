import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// A recording's video: the worker starts it into the recording's next file while the machine runs, and the index
// names it and, once it ends, its summary and SHA-256; a refusal, a spent budget or low room is a line, never the
// agent's problem (ADR-0101 point 13).
extension SessionRecorderTests {
    static let videoData = Data("hevc in mp4".utf8)

    func recordsVideo(_ setting: RecordingSetting = .video) {
        var machine = Self.machine
        machine.setting = setting
        source.add(machine)
    }

    // A recording opened by a read, whose video the worker started, with what the worker wrote in its file.
    func videoRecording(_ recorder: SessionRecorder) async throws -> RecordingID {
        await serve(recorder, call(10, "info"))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { lines.contains { $0.type == .video } }
        let id = try #require(self.id)
        store.seed(id, machine: Self.machine.id, files: [RecordingFiles.video(1): Self.videoData])
        return id
    }

    func videoEnds() -> [RecordingIndexLine] {
        lines.filter { $0.type == .videoEnd }
    }

    @Test func startsAndStopsTheVideoWithTheRecording() async throws {
        recordsVideo()
        let recorder = recorder()
        let id = try await videoRecording(recorder)
        let start = try #require(source.videoStarts.first)
        #expect(start.machine == Self.machine.id && start.session == Self.session)
        #expect(start.file == store.folder(of: id, machine: Self.machine.id).appending(path: "video-1.mp4"))
        #expect(start.limits == VideoLimits(maxBytes: Self.limits.video, freeRoom: Self.limits.freeRoom))
        #expect(lines.first { $0.type == .video }?.file == "video-1.mp4")
        await recorder.sessionEnded(Self.session)
        #expect(source.videoStops.map(\.session) == [Self.session])
        #expect(lines.suffix(2).map(\.type) == [.videoEnd, .close], "its end before the close")
        let end = try #require(videoEnds().first)
        #expect(end.file == "video-1.mp4" && end.end == "closed" && end.frames == 5 && end.duration == 1)
        #expect(end.width == 1280 && end.height == 800)
        #expect(end.bytes == UInt64(Self.videoData.count) && end.sha256 == AuditDigest.sha256Hex(Self.videoData))
        let close = try #require(lines.last)
        #expect(close.files == 1 && (close.bytes ?? 0) > UInt64(Self.videoData.count))
    }

    @Test func takesNoVideoOnAMachineRecordedWithout() async throws {
        let recorder = recorder()
        await serve(recorder, call(10, "info"))
        await recorder.sessionEnded(Self.session)
        #expect(source.videoStarts.isEmpty && source.videoStops.isEmpty)
        #expect(!lines.contains { $0.type == .video || $0.type == .videoEnd })
    }

    @Test func writesMissedWhenTheWorkerHasNoEncoder() async throws {
        recordsVideo()
        source.refuseVideos("This Mac has no hardware HEVC encoder, which a recording's video needs.")
        let recorder = recorder()
        await serve(recorder, call(10, "info"))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { lines.contains { $0.type == .missed } }
        let missed = try #require(lines.first { $0.type == .missed })
        #expect(missed.what == "video" && missed.reason?.contains("hardware HEVC encoder") == true)
        recorder.note(event(.state(.running, detail: nil)))
        await serve(recorder, call(11, "info"))
        try await Task.sleep(for: .milliseconds(50))
        #expect(lines.filter { $0.type == .missed }.count == 1, "the worker is not asked again")
        #expect(!lines.contains { $0.type == .video })
        await recorder.sessionEnded(Self.session)
        #expect(source.videoStops.isEmpty && videoEnds().isEmpty)
    }

    static let notAnswering = ServiceError.workerNotAnswering(
        machine: "dev", call: "the recording's video", after: .seconds(10), worker: 77, isInput: false)

    // A start that failed for another reason than a refusal is asked again, and leaves nothing in the worker.
    @Test func triesAgainAfterAStartThatFailed() async throws {
        recordsVideo()
        source.failVideoStarts(Self.notAnswering)
        let recorder = recorder()
        await serve(recorder, call(10, "info"))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { lines.contains { $0.type == .missed } }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { source.videoStops.count == 1 }
        #expect(!lines.contains { $0.type == .video })
        source.failVideoStarts(nil)
        recorder.note(event(.state(.running, detail: nil)))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { lines.contains { $0.type == .video } }
        #expect(source.videoStarts.map(\.file.lastPathComponent) == ["video-1.mp4"])
        #expect(lines.filter { $0.type == .missed }.count == 1)
    }

    // The worker went on with a start whose call ran past its deadline: what it wrote is ended and named.
    @Test func namesAVideoTheWorkerStartedAfterTheDeadline() async throws {
        recordsVideo()
        source.failVideoStarts(Self.notAnswering, startedAnyway: true)
        let recorder = recorder()
        await serve(recorder, call(10, "info"))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { videoEnds().count == 1 }
        let id = try #require(self.id)
        #expect(lines.map(\.type).suffix(3) == [.missed, .video, .videoEnd])
        #expect(videoEnds().first?.file == "video-1.mp4" && videoEnds().first?.end == "closed")
        source.failVideoStarts(nil)
        recorder.note(event(.state(.running, detail: nil)))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { source.videoStarts.count == 2 }
        #expect(source.videoStarts.last?.file.lastPathComponent == "video-2.mp4")
        store.seed(id, machine: Self.machine.id, files: [RecordingFiles.video(2): Self.videoData])
        await recorder.sessionEnded(Self.session)
    }

    @Test func startsTheVideoWhenTheMachineStartsRunning() async throws {
        recordsVideo()
        source.setRunning(false, Self.machine.id)
        let recorder = recorder()
        await serve(recorder, call(10, "info"))
        try await Task.sleep(for: .milliseconds(50))
        #expect(source.videoStarts.isEmpty && !lines.contains { $0.type == .video || $0.type == .missed })
        source.setRunning(true, Self.machine.id)
        recorder.note(event(.state(.running, detail: nil)))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { lines.contains { $0.type == .video } }
        #expect(source.videoStarts.map(\.file.lastPathComponent) == ["video-1.mp4"])
    }

    @Test func endsTheVideoWithTheMachineAndStartsTheNextWhenItRunsAgain() async throws {
        recordsVideo()
        let recorder = recorder()
        let id = try await videoRecording(recorder)
        source.endVideos(
            with: VideoSummary(bytes: 11, frames: 3, duration: 2, width: 1280, height: 800, end: .machineStopped))
        recorder.note(event(.state(.stopped, detail: nil)))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { videoEnds().count == 1 }
        #expect(videoEnds().first?.end == "machineStopped" && videoEnds().first?.frames == 3)
        recorder.note(event(.state(.running, detail: nil)))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            lines.filter { $0.type == .video }.count == 2
        }
        #expect(source.videoStarts.map(\.file.lastPathComponent) == ["video-1.mp4", "video-2.mp4"])
        store.seed(id, machine: Self.machine.id, files: [RecordingFiles.video(2): Self.videoData])
        await recorder.sessionEnded(Self.session)
        #expect(videoEnds().map(\.file) == ["video-1.mp4", "video-2.mp4"])
    }

    @Test func keepsTheFilesDigestWhenTheWorkerEndedWithItsMachine() async throws {
        recordsVideo()
        let recorder = recorder()
        _ = try await videoRecording(recorder)
        source.endVideos(with: nil, workerGone: true)
        recorder.note(event(.state(.failed, detail: "the worker exited")))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { videoEnds().count == 1 }
        let end = try #require(videoEnds().first)
        #expect(end.end == "machineStopped" && end.frames == nil)
        #expect(end.sha256 == AuditDigest.sha256Hex(Self.videoData) && end.bytes == UInt64(Self.videoData.count))
    }

    @Test func namesNoFileForAVideoWithoutAFrame() async throws {
        recordsVideo()
        source.endVideos(with: VideoSummary(bytes: 0, frames: 0, duration: 0, width: 1280, height: 800, end: .closed))
        let recorder = recorder()
        await serve(recorder, call(10, "info"))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { lines.contains { $0.type == .video } }
        await recorder.sessionEnded(Self.session)
        let end = try #require(videoEnds().first)
        #expect(end.frames == 0 && end.sha256 == nil && end.bytes == nil)
        #expect(lines.last?.files == 0)
    }

    @Test func capsTheVideoAndStartsNoOther() async throws {
        recordsVideo()
        let recorder = recorder()
        _ = try await videoRecording(recorder)
        source.endVideos(
            with: VideoSummary(bytes: 11, frames: 9, duration: 2, width: 1280, height: 800, end: .capped))
        recorder.note(event(.state(.stopped, detail: nil)))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { lines.contains { $0.type == .capped } }
        #expect(lines.first { $0.type == .capped }?.budget == .video && videoEnds().first?.end == "capped")
        recorder.note(event(.state(.running, detail: nil)))
        try await Task.sleep(for: .milliseconds(50))
        #expect(source.videoStarts.count == 1)
    }

    @Test func startsWithWhatIsLeftOfTheBudget() async throws {
        recordsVideo()
        var limits = Self.limits
        limits.video = 100
        let recorder = recorder(limits)
        let id = try await videoRecording(recorder)
        recorder.note(event(.state(.stopped, detail: nil)))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { videoEnds().count == 1 }
        recorder.note(event(.state(.running, detail: nil)))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { source.videoStarts.count == 2 }
        #expect(source.videoStarts.last?.limits.maxBytes == 100 - UInt64(Self.videoData.count))
        store.seed(id, machine: Self.machine.id, files: [RecordingFiles.video(2): Data(count: 100)])
        recorder.note(event(.state(.stopped, detail: nil)))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { videoEnds().count == 2 }
        recorder.note(event(.state(.running, detail: nil)))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { lines.contains { $0.type == .capped } }
        #expect(source.videoStarts.count == 2 && lines.first { $0.type == .capped }?.budget == .video)
    }

    @Test func startsNoVideoBelowTheFreeRoom() async throws {
        recordsVideo()
        store.setRoom(HostRoom.toRun - 1)
        let recorder = recorder()
        await serve(recorder, call(10, "info"))
        let missed = try #require(lines.first { $0.type == .missed })
        #expect(missed.what == "video" && missed.reason?.contains("bytes free") == true)
        #expect(source.videoStarts.isEmpty)
    }

    @Test func writesTheEncodersProblemForAFailedVideo() async throws {
        recordsVideo()
        let recorder = recorder()
        _ = try await videoRecording(recorder)
        source.endVideos(
            with: VideoSummary(
                bytes: 11, frames: 4, duration: 1, width: 1280, height: 800, end: .failed, problem: "the encoder failed"
            ))
        await recorder.sessionEnded(Self.session)
        #expect(lines.suffix(3).map(\.type) == [.videoEnd, .missed, .close])
        let missed = try #require(lines.first { $0.type == .missed })
        #expect(missed.what == "video-1.mp4" && missed.reason == "the encoder failed")
        #expect(videoEnds().first?.end == "failed" && videoEnds().first?.sha256 != nil, "what it wrote stays")
    }

    // Low room is said once, at a video's end or a start, until a video starts again.
    @Test func saysOnceThatVideosEndedForRoom() async throws {
        recordsVideo()
        let recorder = recorder()
        let id = try await videoRecording(recorder)
        let lowRoom = VideoSummary(bytes: 11, frames: 4, duration: 1, width: 1280, height: 800, end: .lowRoom)
        source.endVideos(with: lowRoom)
        recorder.note(event(.state(.stopped, detail: nil)))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { videoEnds().count == 1 }
        var missed = lines.filter { $0.type == .missed }
        #expect(missed.count == 1 && missed.first?.what == "video", "\(missed)")
        #expect(missed.first?.reason?.contains("less than") == true, "\(String(describing: missed.first?.reason))")
        store.setRoom(HostRoom.toRun - 1)
        recorder.note(event(.state(.running, detail: nil)))
        try await Task.sleep(for: .milliseconds(50))
        #expect(lines.filter { $0.type == .missed }.count == 1 && source.videoStarts.count == 1)
        store.setRoom(1 << 40)
        recorder.note(event(.state(.running, detail: nil)))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            lines.filter { $0.type == .video }.count == 2
        }
        store.seed(id, machine: Self.machine.id, files: [RecordingFiles.video(2): Self.videoData])
        recorder.note(event(.state(.stopped, detail: nil)))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { videoEnds().count == 2 }
        missed = lines.filter { $0.type == .missed }
        #expect(missed.count == 2 && missed.last?.what == "video", "a video started since: \(missed)")
    }

    // A close during a stop that waits for the worker comes after the video's end, which it counts.
    @Test func closesAfterTheStopUnderWay() async throws {
        recordsVideo()
        source.delayVideoStops(.milliseconds(300))
        let recorder = recorder()
        _ = try await videoRecording(recorder)
        recorder.note(event(.state(.stopped, detail: nil)))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { source.videoStops.count == 1 }
        await recorder.sessionEnded(Self.session)
        #expect(source.videoStops.count == 1)
        #expect(lines.suffix(2).map(\.type) == [.videoEnd, .close])
        #expect(videoEnds().first?.end == "closed" && lines.last?.files == 1)
    }

    // osmatesd's exit waits for a close under way, so the trail closes after its record.
    @Test func closesEverythingBeforeTheTrailDoes() async throws {
        recordsVideo()
        source.delayVideoStops(.milliseconds(300))
        let recorder = recorder()
        _ = try await videoRecording(recorder)
        let ending = Task { await recorder.sessionEnded(Self.session) }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { source.videoStops.count == 1 }
        await recorder.closeAll(.osmatesdExit)
        #expect(closed.count == 1, "the session's close is in the trail")
        #expect(lines.last?.type == .close && lines.last?.closeReason == .sessionEnded)
        await ending.value
    }

    @Test func startsAndStopsTheVideoWhenTheSettingChanges() async throws {
        let recorder = recorder()
        await serve(recorder, call(10, "info"))
        recordsVideo()
        recorder.note(event(.settingsChanged))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { lines.contains { $0.type == .video } }
        let id = try #require(self.id)
        store.seed(id, machine: Self.machine.id, files: [RecordingFiles.video(1): Self.videoData])
        recordsVideo(.on)
        recorder.note(event(.settingsChanged))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { videoEnds().count == 1 }
        #expect(videoEnds().first?.end == "closed" && lines.last?.type == .videoEnd, "the recording goes on")
    }

    @Test func endsEveryVideoBeforeTheTrailCloses() async throws {
        recordsVideo()
        let recorder = recorder()
        _ = try await videoRecording(recorder)
        await recorder.closeAll(.osmatesdExit)
        #expect(lines.suffix(2).map(\.type) == [.videoEnd, .close] && lines.last?.closeReason == .osmatesdExit)
        #expect(source.videoStops.count == 1)
    }

    @Test func closesAnOrphansVideoAtStart() async throws {
        let id = RecordingID()
        let open = try RecordingIndexLine.open(at: clock.now, seq: 3, by: Self.actor, machine: Self.machine).line
        let video = try RecordingIndexLine.video(at: clock.now, file: "video-1.mp4").line
        store.seed(
            id, machine: Self.machine.id,
            files: [RecordingFiles.index: open + video, RecordingFiles.video(1): Self.videoData])
        await recorder().start()
        let lines = store.lines(of: id)
        #expect(lines.suffix(2).map(\.type) == [.videoEnd, .close])
        let end = try #require(lines.first { $0.type == .videoEnd })
        #expect(end.end == "osmatesdLost" && end.sha256 == AuditDigest.sha256Hex(Self.videoData))
    }
}
