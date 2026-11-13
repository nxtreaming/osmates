import Foundation
import Metal
import Testing

@testable import MetalProbeCore

@Suite struct BenchmarkTests {
    @Test func aChainThatDidNotSettleIsRefused() throws {
        try ComputeBenchmark.check([Float](repeating: 0.5, count: 8))
        #expect(throws: ProbeError.self) { try ComputeBenchmark.check([0.5, 0.5, 0.25]) }
        #expect(throws: ProbeError.self) { try ComputeBenchmark.check([0, 0]) }
    }

    @Test func aPixelOutsideTheBlendIsRefused() throws {
        try RenderBenchmark.check([127, 128, 129, 128])
        #expect(throws: ProbeError.self) { try RenderBenchmark.check([128, 128, 0, 128]) }
        #expect(throws: ProbeError.self) { try RenderBenchmark.check([255]) }
    }

    @Test func theComputeWorkIsTheKernels() {
        // 1,048,576 threads, 1,024 steps, four float4 fused multiply-adds a step.
        #expect(ComputeBenchmark.floatOperations == 1_048_576 * 1_024 * 4 * 4 * 2)
    }

    @Test(
        .enabled(if: MTLCreateSystemDefaultDevice() != nil, "needs a Metal device"),
        .timeLimit(.minutes(1)))
    func measuresThisMacsGPU() throws {
        let report = try MetalProbe.measure(samples: 2, warmUps: 1)
        let device = report.device
        #expect(!device.name.isEmpty)
        #expect(!device.families.isEmpty)
        #expect(Set(device.families).isSubset(of: GPUFamilies.all.map(\.name)))
        #expect((1...2).contains(device.argumentBuffersTier))
        #expect(device.maxBufferLength > 0 && device.maxThreadgroupMemoryLength > 0)
        #expect(report.operatingSystem.version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil)
        #expect(!report.operatingSystem.build.isEmpty)
        #expect(report.compute.samples.count == 2 && report.render.samples.count == 2)
        #expect((report.compute.samples + report.render.samples).allSatisfy { $0.wallMilliseconds > 0 })
        let render = [report.render.width, report.render.height, report.render.layers]
        #expect(render == [RenderBenchmark.width, RenderBenchmark.height, RenderBenchmark.layers])
        #expect(try JSONDecoder().decode(MetalReport.self, from: report.json()) == report)
    }
}
