import Metal

public enum ComputeBenchmark {
    public static let threads = 1 << 20
    public static let iterations: UInt32 = 1024
    // Four float4 chains, each step a multiply and an add on four lanes.
    public static let floatOperations = threads * Int(iterations) * 4 * 4 * 2
    static let multiplier: Float = 0.5
    static let addend: Float = 0.25
    // v = v * 0.5 + 0.25 settles on 0.5 within a few dozen steps, from any start the kernel uses.
    static let expected: Float = 0.5

    static let source = """
        #include <metal_stdlib>
        using namespace metal;

        kernel void chains(device float4 *out [[buffer(0)]], constant float2 &step [[buffer(1)]],
                           constant uint &iterations [[buffer(2)]], uint id [[thread_position_in_grid]]) {
            float4 a = float4(step.x);
            float4 b = float4(step.y);
            float4 v0 = float4(float(id & 255u) * 0.001f);
            float4 v1 = v0 + 0.25f;
            float4 v2 = v0 + 0.5f;
            float4 v3 = v0 + 0.75f;
            for (uint i = 0; i < iterations; i++) {
                v0 = fma(v0, a, b);
                v1 = fma(v1, a, b);
                v2 = fma(v2, a, b);
                v3 = fma(v3, a, b);
            }
            out[id] = (v0 + v1 + v2 + v3) * 0.25f;
        }
        """

    static func run(on queue: any MTLCommandQueue, samples: Int, warmUps: Int) throws -> ComputeResult {
        let device = queue.device
        let library = try MetalProbe.library(source, on: device)
        guard let function = library.makeFunction(name: "chains") else {
            throw ProbeError.unavailable("compute function")
        }
        let pipeline = try device.makeComputePipelineState(function: function)
        let length = threads * MemoryLayout<SIMD4<Float>>.stride
        guard let output = device.makeBuffer(length: length, options: .storageModeShared) else {
            throw ProbeError.unavailable("buffer of \(length) bytes")
        }
        // A power of two, so it divides the grid.
        let width = 1 << (Int.bitWidth - 1 - min(256, pipeline.maxTotalThreadsPerThreadgroup).leadingZeroBitCount)
        var timings: [Timing] = []
        for run in 0..<(warmUps + samples) {
            guard let buffer = queue.makeCommandBuffer(), let encoder = buffer.makeComputeCommandEncoder() else {
                throw ProbeError.unavailable("compute command buffer")
            }
            encoder.setComputePipelineState(pipeline)
            encoder.setBuffer(output, offset: 0, index: 0)
            let step = SIMD2(multiplier, addend)
            withUnsafePointer(to: step) { encoder.setBytes($0, length: MemoryLayout.size(ofValue: step), index: 1) }
            withUnsafePointer(to: iterations) {
                encoder.setBytes($0, length: MemoryLayout.size(ofValue: iterations), index: 2)
            }
            encoder.dispatchThreadgroups(
                MTLSize(width: threads / width, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
            encoder.endEncoding()
            let timing = try MetalProbe.timed(buffer)
            if run >= warmUps {
                timings.append(timing)
            }
        }
        let values = UnsafeBufferPointer(
            start: output.contents().bindMemory(to: Float.self, capacity: threads * 4), count: threads * 4)
        try check(values)
        return ComputeResult(threads: threads, floatOperations: floatOperations, samples: timings)
    }

    static func check(_ values: some Collection<Float>) throws {
        if let index = values.firstIndex(where: { abs($0 - expected) > 1e-6 }) {
            throw ProbeError.wrongResult("a chain ended at \(values[index]), not \(expected)")
        }
    }
}
