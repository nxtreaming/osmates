import Foundation
import OSMatesDomain

// A recording's video in the worker, into the file osmatesd named (ADR-0101 point 13).
struct RunnerVideo: Sendable {
    var recording: any VideoRecording
    var file: URL
    var limits: VideoLimits
}

// Frames go in only while the video's session holds the lease and the person has not paused it. A video ends when
// osmatesd stops it, the machine stops, osmatesd is lost, or its volume has less room than a machine needs to run;
// what one that ended without osmatesd left waits for its stopVideo.
extension VirtualMachineRunner {
    // A stop of the session's video waits for its start, so a start past osmatesd's deadline leaves no video behind.
    public func startVideo(into file: URL, session: AgentSessionID, limits: VideoLimits) async throws {
        let start = Task { try await self.beginVideo(into: file, session: session, limits: limits) }
        videoStarts[session] = start
        defer {
            if videoStarts[session] == start {
                videoStarts[session] = nil
            }
        }
        try await start.value
    }

    private func beginVideo(into file: URL, session: AgentSessionID, limits: VideoLimits) async throws {
        guard let machine, !state.isFinal, await machine.isRunning else {
            throw ServiceError.workerNotReady(machineName)
        }
        // One a session: one an osmatesd before this one left ends first.
        if let left = videos.removeValue(forKey: session) {
            _ = await left.recording.finish(.osmatesdLost)
        }
        endedVideos[session] = nil
        let recording: any VideoRecording
        do {
            recording = try await machine.recordVideo(into: file, limits: limits)
        } catch {
            throw ServiceError.videoRefused(String(describing: error))
        }
        // The stop's report ended the machine's videos while this one started.
        guard !state.isFinal else {
            endedVideos[session] = Task { await recording.finish(.machineStopped) }
            return
        }
        videos[session] = RunnerVideo(recording: recording, file: file, limits: limits)
        await recording.hold(!drives(session))
        watchVideoRoom()
    }

    public func stopVideo(session: AgentSessionID) async throws -> VideoSummary? {
        _ = try? await videoStarts[session]?.value
        if let video = videos.removeValue(forKey: session) {
            return await video.recording.finish(.closed)
        }
        return await endedVideos.removeValue(forKey: session)?.value
    }

    func noteVideoControl() async {
        for (session, video) in videos {
            await video.recording.hold(!drives(session))
        }
    }

    // Within a deadline: a writer that never finishes holds back no report, and its fragments still play.
    func endVideos(_ end: VideoEnd) async {
        let ending = videos
        videos = [:]
        videoRoomWatch?.cancel()
        videoRoomWatch = nil
        var ends: [Task<VideoSummary, Never>] = []
        for (session, video) in ending {
            let ended = Task { await video.recording.finish(end) }
            endedVideos[session] = ended
            ends.append(ended)
        }
        guard !ends.isEmpty else { return }
        _ = try? await withDeadline(timing.videoEndLimit, on: timing.clock) { [ends] in
            for ended in ends {
                _ = await ended.value
            }
        }
    }

    private func drives(_ session: AgentSessionID) -> Bool {
        guard let control else { return false }
        return control.lease.holder.session == session && !control.isPaused
    }

    private func watchVideoRoom() {
        guard videoRoomWatch == nil, let capacity else { return }
        let interval = timing.videoRoomCheck
        videoRoomWatch = Task { [weak self, clock = timing.clock] in
            while !Task.isCancelled {
                try? await clock.sleep(for: interval)
                guard let self, await self.endVideosWithoutRoom(capacity) else { return }
            }
        }
    }

    // False once no video is left to watch.
    private func endVideosWithoutRoom(_ capacity: @Sendable (URL) throws -> LibraryVolume) async -> Bool {
        for (session, video) in videos {
            guard let free = try? capacity(video.file.deletingLastPathComponent()).free, free < video.limits.freeRoom
            else { continue }
            videos[session] = nil
            log(
                "A recording's video ended: its volume has \(free) bytes free, under the \(video.limits.freeRoom) machines need."
            )
            let ended = Task { await video.recording.finish(.lowRoom) }
            endedVideos[session] = ended
            _ = await ended.value
        }
        guard !videos.isEmpty else {
            videoRoomWatch = nil
            return false
        }
        return true
    }
}
