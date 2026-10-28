import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

extension JobQueueTests {
    // A throwaway run's clone is muted with the microphone off, though the person's source plays (ADR-0099 point 11).
    @Test func aThrowawayRunIsMuted() async throws {
        var source = try await source(.windows)
        source.sound = SoundSettings(muted: false, microphone: true)
        try await store.update(source)

        let job = try await jobs.startJob(.run(RunRequest(source: "base", process: GuestProcessRequest(["echo"]))))
        var clone: MachineConfiguration?
        for _ in 0..<500 where clone == nil {
            if let id = launcher.launched.first(where: { $0 != source.id }) {
                clone = await store.configurations[id]
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(clone?.sound == .quiet)
        try await jobs.cancelJob(job.id)
    }
}
