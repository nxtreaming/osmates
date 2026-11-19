import CVulkan
import Testing

extension KosmicKrispFeatureTests {
    // The Windows 3D driver makes shared textures linear, as host memory sharing needs, and Direct3D renders to them.
    @Test(
        .enabled(if: KosmicKrispFeatureTests.hasMetal4),
        arguments: [(format: VK_FORMAT_B8G8R8A8_UNORM, bgra: true), (VK_FORMAT_R8G8B8A8_UNORM, false)])
    func rendersAndBlendsIntoALinearImage(format: VkFormat, bgra: Bool) throws {
        let device = try VulkanDevice(VulkanInstance.bundledKosmicKrisp())
        let features = try device.linearTilingFeatures(of: format)
        #expect(features & VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT.rawValue != 0)
        #expect(features & VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BLEND_BIT.rawValue != 0)
        try #require(try device.takesLinear2DImage(of: format, usage: VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT))

        let target = try device.linearImage(
            format: format, width: 64, height: 64, usage: VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT)
        let layout = try device.pipelineLayout(
            pushConstants: VkPushConstantRange(stageFlags: VK_SHADER_STAGE_FRAGMENT_BIT.rawValue, offset: 0, size: 16))
        let pipeline = try device.graphicsPipeline(
            vertex: SPIRVModule.coversTheViewport(), fragment: SPIRVModule.fillsWithThePushedColor(), layout: layout,
            colorFormat: format)
        try device.submit { commands in
            try commands.readyForRendering(target.image)
            try commands.beginRendering(target.view, width: 64, height: 64, clear: (0, 0, 1, 1))
            try commands.bind(pipeline, at: VK_PIPELINE_BIND_POINT_GRAPHICS)
            try commands.setViewport(width: 64, height: 64)
            try commands.setScissor(x: 0, y: 0, width: 32, height: 64)
            try commands.push([1, 0, 0, 1], layout: layout, stages: VK_SHADER_STAGE_FRAGMENT_BIT)
            try commands.draw(vertices: 3)
            try commands.setScissor(x: 0, y: 0, width: 64, height: 32)
            try commands.push([0, 1, 0, 0.5], layout: layout, stages: VK_SHADER_STAGE_FRAGMENT_BIT)
            try commands.draw(vertices: 3)
            try commands.endRendering()
            try commands.renderingVisibleToTheHost(target.image)
        }

        func rgba(_ x: Int, _ y: Int) -> [Int] {
            let bytes = target.pixel(x, y).map(Int.init)
            return bgra ? [bytes[2], bytes[1], bytes[0], bytes[3]] : bytes
        }
        func near(_ pixel: [Int], _ expected: [Int]) -> Bool {
            zip(pixel, expected).allSatisfy { abs($0 - $1) <= 1 }
        }
        #expect(near(rgba(16, 16), [128, 128, 0, 255]), "green at half alpha over red")
        #expect(near(rgba(48, 16), [0, 128, 128, 255]), "green at half alpha over the clear")
        #expect(rgba(16, 48) == [255, 0, 0, 255], "red")
        #expect(rgba(48, 48) == [0, 0, 255, 255], "the clear")
    }

    // dxil-spirv asks every DXBC shader to flush 32-bit denormals, which the driver does not offer.
    @Test(.enabled(if: KosmicKrispFeatureTests.hasMetal4)) func flushesDenormalsWhereAShaderAsks() throws {
        let device = try VulkanDevice(VulkanInstance.bundledKosmicKrisp())
        let inputs: [UInt32] = [
            0x0000_0001, 0x8000_0001, 0x007F_FFFF, 0x807F_FFFF, 0x0080_0000, 0x8080_0000, 0x3FC0_0000, 0xC000_0000,
        ]

        func run(flushingDenormals: Bool) throws -> [UInt32] {
            let (buffer, contents) = try device.hostBuffer(size: 64)
            for (index, value) in inputs.enumerated() {
                contents.storeBytes(of: value, toByteOffset: index * 4, as: UInt32.self)
            }
            let (set, setLayout) = try device.storageBufferSet(buffer)
            let layout = try device.pipelineLayout(setLayout: setLayout)
            let pipeline = try device.computePipeline(
                SPIRVModule.multipliesByOne(flushingDenormals: flushingDenormals), layout: layout)
            try device.submit { commands in
                try commands.bind(pipeline, at: VK_PIPELINE_BIND_POINT_COMPUTE)
                try commands.bind(set, layout: layout, at: VK_PIPELINE_BIND_POINT_COMPUTE)
                try commands.dispatch(groups: 1)
                try commands.computeWritesVisibleToTheHost()
            }
            return (8..<16).map { contents.load(fromByteOffset: $0 * 4, as: UInt32.self) }
        }

        // Vulkan leaves the sign of a flushed denormal to the implementation.
        let flushed = try run(flushingDenormals: true)
        for (input, output) in zip(inputs, flushed) {
            if input & 0x7F80_0000 == 0 {
                #expect(output & 0x7FFF_FFFF == 0, "0x\(String(input, radix: 16)) flushed")
            } else {
                #expect(output == input)
            }
        }
        #expect(try run(flushingDenormals: false) == inputs, "kept where the shader does not ask")
    }
}
