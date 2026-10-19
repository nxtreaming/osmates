import OSMatesDomain
import OSMatesPresentation
import Testing

struct CreationProgressTests {
    @Test func fractionForEveryStep() {
        let cases: [(CreationStep, CreationProgress.Phase, Double?)] = [
            (.preparing, .preparing, nil), (.downloading(received: 1, total: 4), .downloading, 0.25),
            (.verifying, .verifying, nil), (.unpacking, .unpacking, nil),
            (.copyingInstallationFile(copied: 3, total: 4), .copying, 0.75),
            (.installingMacOS(fraction: 0.5), .installing, 0.5), (.finishing, .finishing, nil),
            (.stopping, .stopping, nil),
        ]
        for (step, phase, fraction) in cases {
            let progress = CreationProgress(step)
            #expect(progress.phase == phase && progress.fraction == fraction, "\(step)")
        }
    }

    @Test func windowsInstallIsIndeterminate() {
        let progress = CreationProgress(.installingWindows)
        #expect(progress.phase == .installing && progress.fraction == nil)
    }

    // A resumed download counts what the earlier attempt fetched.
    @Test func downloadFractionCountsTheResumedPart() {
        let progress = CreationProgress(.downloading(received: 600, total: 1000))
        #expect(progress.fraction == 0.6 && progress.completed == 600 && progress.total == 1000)
        #expect(CreationProgress(.downloading(received: 600, total: nil)).fraction == nil)
    }
}
