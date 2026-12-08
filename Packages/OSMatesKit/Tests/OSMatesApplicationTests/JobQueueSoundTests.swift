import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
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
        try await eventually {
            if let id = launcher.launched.first(where: { $0 != source.id }) {
                clone = await store.configurations[id]
            }
            return clone != nil
        }

        #expect(clone?.sound == .quiet)
        try await jobs.cancelJob(job.id)
    }
}
