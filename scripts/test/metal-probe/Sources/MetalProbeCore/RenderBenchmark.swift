import Metal

public enum RenderBenchmark {
    public static let width = 2048
    public static let height = 2048
    public static let layers = 32
    // Each layer adds 4 of 255, so 32 blended layers give 128.
    static let channel: Float = 4 / 255
    static let expected: ClosedRange<UInt8> = 127...129

    static let source = """
        #include <metal_stdlib>
        using namespace metal;

        struct Cover {
            float4 position [[position]];
        };

        vertex Cover cover(uint vertex_id [[vertex_id]]) {
            float2 corner = float2((vertex_id << 1) & 2, vertex_id & 2);
            return Cover { float4(corner * 2.0f - 1.0f, 0.0f, 1.0f) };
        }

        fragment float4 shade(Cover in [[stage_in]], constant float4 &color [[buffer(0)]],
                              constant float &scale [[buffer(1)]]) {
            float2 point = in.position.xy * 0.01f;
            float wave = 0.0f;
            for (int i = 1; i <= 8; i++) {
                wave += sin(point.x * float(i)) * cos(point.y * float(i));
            }
            return color + scale * wave;
        }
        """

    static func run(on queue: any MTLCommandQueue, samples: Int, warmUps: Int) throws -> RenderResult {
        let device = queue.device
        let library = try MetalProbe.library(source, on: device)
        let pipeline = try device.makeRenderPipelineState(descriptor: try descriptor(library))
        let target = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        target.usage = .renderTarget
        target.storageMode = .private
        let length = width * height * 4
        guard let texture = device.makeTexture(descriptor: target),
            let readback = device.makeBuffer(length: length, options: .storageModeShared)
        else {
            throw ProbeError.unavailable("render target of \(width) x \(height)")
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        var timings: [Timing] = []
        for run in 0..<(warmUps + samples) {
            guard let buffer = queue.makeCommandBuffer(),
                let encoder = buffer.makeRenderCommandEncoder(descriptor: pass)
            else {
                throw ProbeError.unavailable("render command buffer")
            }
            encoder.setRenderPipelineState(pipeline)
            let color = SIMD4(repeating: channel)
            withUnsafePointer(to: color) {
                encoder.setFragmentBytes($0, length: MemoryLayout.size(ofValue: color), index: 0)
            }
            // Zero at run time: the shading loop runs and leaves the color as it is.
            let scale: Float = 0
            withUnsafePointer(to: scale) {
                encoder.setFragmentBytes($0, length: MemoryLayout.size(ofValue: scale), index: 1)
            }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3, instanceCount: layers)
            encoder.endEncoding()
            let timing = try MetalProbe.timed(buffer)
            if run >= warmUps {
                timings.append(timing)
            }
        }
        guard let buffer = queue.makeCommandBuffer(), let blit = buffer.makeBlitCommandEncoder() else {
            throw ProbeError.unavailable("blit command buffer")
        }
        blit.copy(
            from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: width, height: height, depth: 1), to: readback, destinationOffset: 0,
            destinationBytesPerRow: width * 4, destinationBytesPerImage: length)
        blit.endEncoding()
        _ = try MetalProbe.timed(buffer)
        try check(UnsafeRawBufferPointer(start: readback.contents(), count: length))
        return RenderResult(width: width, height: height, layers: layers, samples: timings)
    }

    static func descriptor(_ library: any MTLLibrary) throws -> MTLRenderPipelineDescriptor {
        guard let vertex = library.makeFunction(name: "cover"), let fragment = library.makeFunction(name: "shade")
        else {
            throw ProbeError.unavailable("render functions")
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        guard let attachment = descriptor.colorAttachments[0] else { throw ProbeError.unavailable("color attachment") }
        attachment.pixelFormat = .rgba8Unorm
        attachment.isBlendingEnabled = true
        attachment.rgbBlendOperation = .add
        attachment.alphaBlendOperation = .add
        attachment.sourceRGBBlendFactor = .one
        attachment.sourceAlphaBlendFactor = .one
        attachment.destinationRGBBlendFactor = .one
        attachment.destinationAlphaBlendFactor = .one
        return descriptor
    }

    static func check(_ bytes: some Collection<UInt8>) throws {
        if let byte = bytes.first(where: { !expected.contains($0) }) {
            throw ProbeError.wrongResult(
                "a pixel's channel is \(byte), not \(expected.lowerBound) to \(expected.upperBound)")
        }
    }
}
