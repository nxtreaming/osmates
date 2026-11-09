import Testing

@testable import OSMatesGPU

// A Retina window shows each guest pixel as a whole square at twice the size, which the nearest pixel keeps sharp.
@Suite struct GPUFrameTests {
    @Test func scalesWholeOnlyByOneFactorOnBothSides() {
        let shown = GPURectangle(x: 0, y: 0, width: 1280, height: 800)
        #expect(shown.scalesWhole(toWidth: 1280, height: 800))
        #expect(shown.scalesWhole(toWidth: 2560, height: 1600))
        #expect(shown.scalesWhole(toWidth: 3840, height: 2400))
        #expect(!shown.scalesWhole(toWidth: 1920, height: 1200), "one and a half")
        #expect(!shown.scalesWhole(toWidth: 2560, height: 800), "two across, one down")
        #expect(!shown.scalesWhole(toWidth: 2560, height: 1601))
        #expect(!shown.scalesWhole(toWidth: 640, height: 400), "a half filters")
        #expect(!shown.scalesWhole(toWidth: 0, height: 0))
        #expect(!GPURectangle(x: 0, y: 0, width: 0, height: 800).scalesWhole(toWidth: 2560, height: 1600))
    }
}
