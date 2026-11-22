import Foundation
import OSMatesDomain
import Testing

// A creation job keeps each step it went through, so that a follower that reads once a second shows the steps that
// came and went between two reads, the last one too.
@Suite struct JobCreationStepsTests {
    func status(_ steps: [CreationStep], progress: CreationStep? = nil) -> JobStatus {
        var status = JobStatus(id: JobID(), kind: .createMachine, summary: "Create om", machine: "om")
        for step in steps {
            status.note(step)
        }
        status.progress = (progress ?? steps.last).map { JobProgress($0) }
        return status
    }

    @Test func aStepOfTheSameKindTakesThePlaceOfTheLast() {
        let made = status([
            .preparing, .installingLinux(installer: .omarchy), .installingDesktop(fraction: 0.5),
            .installingDesktop(fraction: 0.7), .installingDesktop(fraction: 1), .finishing,
        ])
        #expect(
            made.creationSteps == [
                .preparing, .installingLinux(installer: .omarchy), .installingDesktop(fraction: 1), .finishing,
            ])
    }

    @Test func theLogKeepsItsNewestSteps() {
        var status = JobStatus(id: JobID(), kind: .createMachine, summary: "Create om", machine: "om")
        for index in 0..<(JobStatus.creationStepLimit * 2) {
            status.note(index.isMultiple(of: 2) ? .installingWindows : .waitingForMachine)
        }
        #expect(status.creationSteps?.count == JobStatus.creationStepLimit)
        #expect(status.creationSteps?.last == .waitingForMachine)
    }

    // Two reads a second apart, with the desktop's whole set-up between them.
    @Test func aFollowerShowsEveryStepOnce() {
        var follower = JobProgressFollower()
        let first = follower.news(in: status([.preparing, .installingLinux(installer: .omarchy)]))
        #expect(first == [JobProgress(.preparing), JobProgress(.installingLinux(installer: .omarchy))])

        let second = follower.news(
            in: status([
                .preparing, .installingLinux(installer: .omarchy), .installingDesktop(fraction: 0.6),
                .installingDesktop(fraction: 1), .finishing,
            ]))
        #expect(second == [JobProgress(.installingDesktop(fraction: 1)), JobProgress(.finishing)])
        #expect(
            follower.news(
                in: status([
                    .preparing, .installingLinux(installer: .omarchy), .installingDesktop(fraction: 1), .finishing,
                ])
            ).isEmpty)
    }

    // A pause or a message of the job's own shows after the steps, and only once.
    @Test func theProgressFollowsTheSteps() {
        var follower = JobProgressFollower()
        var paused = status([.preparing, .installingWindows])
        paused.progress = JobProgress(.installingWindows, pauseReason: "the volume is full")
        #expect(
            follower.news(in: paused) == [
                JobProgress(.preparing), JobProgress(.installingWindows),
                JobProgress(.installingWindows, pauseReason: "the volume is full"),
            ])
        #expect(follower.news(in: paused).isEmpty)

        var other = JobStatus(id: JobID(), kind: .startMachine, summary: "Start dev", machine: "dev")
        other.progress = JobProgress(message: "Starting dev")
        var fresh = JobProgressFollower()
        #expect(fresh.news(in: other) == [JobProgress(message: "Starting dev")])
    }
}
