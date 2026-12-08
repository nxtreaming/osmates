import CVulkan
import Foundation

final class VulkanDevice {
    // Every vkCreate and vkDestroy function of a device's objects has one of these shapes.
    typealias Create =
        @convention(c) (
            VkDevice?, UnsafeRawPointer?, UnsafePointer<VkAllocationCallbacks>?, UnsafeMutablePointer<OpaquePointer?>?
        ) -> VkResult
    typealias Destroy = @convention(c) (VkDevice?, OpaquePointer?, UnsafePointer<VkAllocationCallbacks>?) -> Void

    static let firstColorLevelAndLayer = VkImageSubresourceRange(
        aspectMask: VK_IMAGE_ASPECT_COLOR_BIT.rawValue, baseMipLevel: 0, levelCount: 1, baseArrayLayer: 0,
        layerCount: 1)

    let vulkan: VulkanInstance
    let handle: VkDevice
    private let queue: VkQueue
    private let commandPool: VkCommandPool
    private let arena = VulkanArena()
    private var cleanups: [() -> Void] = []

    init(_ vulkan: VulkanInstance, extensions: [String] = []) throws {
        self.vulkan = vulkan
        var familyCount: UInt32 = 8
        var families = [VkQueueFamilyProperties](repeating: VkQueueFamilyProperties(), count: 8)
        try vulkan.function(
            "vkGetPhysicalDeviceQueueFamilyProperties", as: PFN_vkGetPhysicalDeviceQueueFamilyProperties.self)(
                vulkan.physicalDevice, &familyCount, &families)
        let graphicsAndCompute = VK_QUEUE_GRAPHICS_BIT.rawValue | VK_QUEUE_COMPUTE_BIT.rawValue
        guard
            let family = families.prefix(Int(familyCount)).firstIndex(where: {
                $0.queueFlags & graphicsAndCompute == graphicsAndCompute
            })
        else { throw VulkanFailure.missing("a queue family that draws and computes") }

        var queueInfo = VkDeviceQueueCreateInfo()
        queueInfo.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO
        queueInfo.queueFamilyIndex = UInt32(family)
        queueInfo.queueCount = 1
        queueInfo.pQueuePriorities = arena.value(Float(1))
        var vulkan13 = VkPhysicalDeviceVulkan13Features()
        vulkan13.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES
        vulkan13.dynamicRendering = VK_TRUE
        var deviceInfo = VkDeviceCreateInfo()
        deviceInfo.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO
        deviceInfo.pNext = UnsafeRawPointer(arena.value(vulkan13))
        deviceInfo.queueCreateInfoCount = 1
        deviceInfo.pQueueCreateInfos = arena.value(queueInfo)
        if !extensions.isEmpty {
            deviceInfo.enabledExtensionCount = UInt32(extensions.count)
            let arena = arena
            deviceInfo.ppEnabledExtensionNames = arena.values(extensions.map { Optional(arena.string($0)) })
        }
        var device: VkDevice?
        try VulkanFailure.check(
            vulkan.function("vkCreateDevice", as: PFN_vkCreateDevice.self)(
                vulkan.physicalDevice, &deviceInfo, nil, &device),
            "vkCreateDevice")
        guard let device else { throw VulkanFailure.missing("a device") }
        handle = device

        var queue: VkQueue?
        try vulkan.function("vkGetDeviceQueue", as: PFN_vkGetDeviceQueue.self)(device, UInt32(family), 0, &queue)
        var poolInfo = VkCommandPoolCreateInfo()
        poolInfo.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO
        poolInfo.queueFamilyIndex = UInt32(family)
        var pool: VkCommandPool?
        let created = try vulkan.function("vkCreateCommandPool", as: PFN_vkCreateCommandPool.self)(
            device, &poolInfo, nil, &pool)
        guard let queue, created == VK_SUCCESS, let pool else {
            try vulkan.function("vkDestroyDevice", as: PFN_vkDestroyDevice.self)(device, nil)
            throw VulkanFailure.result("vkCreateCommandPool", created.rawValue)
        }
        self.queue = queue
        commandPool = pool
        try destroyLater(pool, with: "vkDestroyCommandPool")
    }

    deinit {
        for cleanup in cleanups.reversed() { cleanup() }
        if let destroy = try? vulkan.function("vkDestroyDevice", as: PFN_vkDestroyDevice.self) {
            destroy(handle, nil)
        }
    }

    func linearTilingFeatures(of format: VkFormat) throws -> VkFormatFeatureFlags {
        var properties = VkFormatProperties()
        try vulkan.function("vkGetPhysicalDeviceFormatProperties", as: PFN_vkGetPhysicalDeviceFormatProperties.self)(
            vulkan.physicalDevice, format, &properties)
        return properties.linearTilingFeatures
    }

    func takesLinear2DImage(of format: VkFormat, usage: VkImageUsageFlagBits) throws -> Bool {
        var properties = VkImageFormatProperties()
        let result = try vulkan.function(
            "vkGetPhysicalDeviceImageFormatProperties", as: PFN_vkGetPhysicalDeviceImageFormatProperties.self)(
                vulkan.physicalDevice, format, VK_IMAGE_TYPE_2D, VK_IMAGE_TILING_LINEAR, usage.rawValue, 0, &properties)
        return result == VK_SUCCESS
    }

    func create<Info>(_ name: String, _ info: Info, destroyWith destroyer: String) throws -> OpaquePointer {
        var object: OpaquePointer?
        try VulkanFailure.check(
            vulkan.function(name, as: Create.self)(handle, UnsafeRawPointer(arena.value(info)), nil, &object), name)
        guard let object else { throw VulkanFailure.missing(name) }
        try destroyLater(object, with: destroyer)
        return object
    }

    private func destroyLater(_ object: OpaquePointer, with name: String) throws {
        let destroy = try vulkan.function(name, as: Destroy.self)
        let device = handle
        cleanups.append { destroy(device, object, nil) }
    }

    private func hostMemory(_ requirements: VkMemoryRequirements) throws -> VkDeviceMemory {
        var properties = VkPhysicalDeviceMemoryProperties()
        try vulkan.function("vkGetPhysicalDeviceMemoryProperties", as: PFN_vkGetPhysicalDeviceMemoryProperties.self)(
            vulkan.physicalDevice, &properties)
        let types = elements(of: properties.memoryTypes, as: VkMemoryType.self, count: Int(properties.memoryTypeCount))
        let hostVisibleAndCoherent =
            VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT.rawValue | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT.rawValue
        guard
            let type = types.indices.first(where: {
                requirements.memoryTypeBits & (1 << $0) != 0
                    && types[$0].propertyFlags & hostVisibleAndCoherent == hostVisibleAndCoherent
            })
        else { throw VulkanFailure.noMemoryType }
        var allocateInfo = VkMemoryAllocateInfo()
        allocateInfo.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO
        allocateInfo.allocationSize = requirements.size
        allocateInfo.memoryTypeIndex = UInt32(type)
        return try create("vkAllocateMemory", allocateInfo, destroyWith: "vkFreeMemory")
    }

    private func map(_ memory: VkDeviceMemory) throws -> UnsafeMutableRawPointer {
        var mapped: UnsafeMutableRawPointer?
        try VulkanFailure.check(
            vulkan.function("vkMapMemory", as: PFN_vkMapMemory.self)(handle, memory, 0, VK_WHOLE_SIZE, 0, &mapped),
            "vkMapMemory")
        guard let mapped else { throw VulkanFailure.missing("a mapping") }
        return mapped
    }

    struct LinearImage {
        let image: VkImage
        let view: VkImageView
        let pixels: UnsafeMutableRawPointer
        let rowPitch: Int

        func pixel(_ x: Int, _ y: Int) -> [UInt8] {
            (0..<4).map { pixels.load(fromByteOffset: y * rowPitch + x * 4 + $0, as: UInt8.self) }
        }
    }

    func linearImage(format: VkFormat, width: UInt32, height: UInt32, usage: VkImageUsageFlagBits) throws
        -> LinearImage
    {
        var info = VkImageCreateInfo()
        info.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO
        info.imageType = VK_IMAGE_TYPE_2D
        info.format = format
        info.extent = VkExtent3D(width: width, height: height, depth: 1)
        info.mipLevels = 1
        info.arrayLayers = 1
        info.samples = VK_SAMPLE_COUNT_1_BIT
        info.tiling = VK_IMAGE_TILING_LINEAR
        info.usage = usage.rawValue
        info.sharingMode = VK_SHARING_MODE_EXCLUSIVE
        info.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED
        let image = try create("vkCreateImage", info, destroyWith: "vkDestroyImage")
        var requirements = VkMemoryRequirements()
        try vulkan.function("vkGetImageMemoryRequirements", as: PFN_vkGetImageMemoryRequirements.self)(
            handle, image, &requirements)
        let memory = try hostMemory(requirements)
        try VulkanFailure.check(
            vulkan.function("vkBindImageMemory", as: PFN_vkBindImageMemory.self)(handle, image, memory, 0),
            "vkBindImageMemory")
        var subresource = VkImageSubresource(aspectMask: VK_IMAGE_ASPECT_COLOR_BIT.rawValue, mipLevel: 0, arrayLayer: 0)
        var layout = VkSubresourceLayout()
        try vulkan.function("vkGetImageSubresourceLayout", as: PFN_vkGetImageSubresourceLayout.self)(
            handle, image, &subresource, &layout)

        var viewInfo = VkImageViewCreateInfo()
        viewInfo.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO
        viewInfo.image = image
        viewInfo.viewType = VK_IMAGE_VIEW_TYPE_2D
        viewInfo.format = format
        viewInfo.subresourceRange = Self.firstColorLevelAndLayer
        let view = try create("vkCreateImageView", viewInfo, destroyWith: "vkDestroyImageView")
        return LinearImage(
            image: image, view: view, pixels: try map(memory) + Int(layout.offset), rowPitch: Int(layout.rowPitch))
    }

    func hostBuffer(size: VkDeviceSize) throws -> (buffer: VkBuffer, contents: UnsafeMutableRawPointer) {
        var info = VkBufferCreateInfo()
        info.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO
        info.size = size
        info.usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT.rawValue
        info.sharingMode = VK_SHARING_MODE_EXCLUSIVE
        let buffer = try create("vkCreateBuffer", info, destroyWith: "vkDestroyBuffer")
        var requirements = VkMemoryRequirements()
        try vulkan.function("vkGetBufferMemoryRequirements", as: PFN_vkGetBufferMemoryRequirements.self)(
            handle, buffer, &requirements)
        let memory = try hostMemory(requirements)
        try VulkanFailure.check(
            vulkan.function("vkBindBufferMemory", as: PFN_vkBindBufferMemory.self)(handle, buffer, memory, 0),
            "vkBindBufferMemory")
        return (buffer, try map(memory))
    }

    func storageBufferSet(_ buffer: VkBuffer) throws -> (set: VkDescriptorSet, layout: VkDescriptorSetLayout) {
        var binding = VkDescriptorSetLayoutBinding()
        binding.binding = 0
        binding.descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER
        binding.descriptorCount = 1
        binding.stageFlags = VK_SHADER_STAGE_COMPUTE_BIT.rawValue
        var layoutInfo = VkDescriptorSetLayoutCreateInfo()
        layoutInfo.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO
        layoutInfo.bindingCount = 1
        layoutInfo.pBindings = arena.value(binding)
        let layout = try create("vkCreateDescriptorSetLayout", layoutInfo, destroyWith: "vkDestroyDescriptorSetLayout")
        var poolInfo = VkDescriptorPoolCreateInfo()
        poolInfo.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO
        poolInfo.maxSets = 1
        poolInfo.poolSizeCount = 1
        poolInfo.pPoolSizes = arena.value(
            VkDescriptorPoolSize(type: VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, descriptorCount: 1))
        let pool = try create("vkCreateDescriptorPool", poolInfo, destroyWith: "vkDestroyDescriptorPool")
        var allocateInfo = VkDescriptorSetAllocateInfo()
        allocateInfo.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO
        allocateInfo.descriptorPool = pool
        allocateInfo.descriptorSetCount = 1
        allocateInfo.pSetLayouts = arena.values([layout])
        var set: VkDescriptorSet?
        try VulkanFailure.check(
            vulkan.function("vkAllocateDescriptorSets", as: PFN_vkAllocateDescriptorSets.self)(
                handle, &allocateInfo, &set),
            "vkAllocateDescriptorSets")
        guard let set else { throw VulkanFailure.missing("a descriptor set") }

        var write = VkWriteDescriptorSet()
        write.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET
        write.dstSet = set
        write.dstBinding = 0
        write.descriptorCount = 1
        write.descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER
        write.pBufferInfo = arena.value(VkDescriptorBufferInfo(buffer: buffer, offset: 0, range: VK_WHOLE_SIZE))
        try vulkan.function("vkUpdateDescriptorSets", as: PFN_vkUpdateDescriptorSets.self)(handle, 1, &write, 0, nil)
        return (set, layout)
    }

    func pipelineLayout(setLayout: VkDescriptorSetLayout? = nil, pushConstants: VkPushConstantRange? = nil) throws
        -> VkPipelineLayout
    {
        var info = VkPipelineLayoutCreateInfo()
        info.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO
        if let setLayout {
            info.setLayoutCount = 1
            info.pSetLayouts = arena.values([setLayout])
        }
        if let pushConstants {
            info.pushConstantRangeCount = 1
            info.pPushConstantRanges = arena.value(pushConstants)
        }
        return try create("vkCreatePipelineLayout", info, destroyWith: "vkDestroyPipelineLayout")
    }

    private func shaderStage(_ words: [UInt32], stage: VkShaderStageFlagBits) throws
        -> VkPipelineShaderStageCreateInfo
    {
        var moduleInfo = VkShaderModuleCreateInfo()
        moduleInfo.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO
        moduleInfo.codeSize = words.count * MemoryLayout<UInt32>.size
        moduleInfo.pCode = arena.values(words)
        var info = VkPipelineShaderStageCreateInfo()
        info.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO
        info.stage = stage
        info.module = try create("vkCreateShaderModule", moduleInfo, destroyWith: "vkDestroyShaderModule")
        info.pName = arena.string("main")
        return info
    }

    func computePipeline(_ words: [UInt32], layout: VkPipelineLayout) throws -> VkPipeline {
        var info = VkComputePipelineCreateInfo()
        info.sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO
        info.stage = try shaderStage(words, stage: VK_SHADER_STAGE_COMPUTE_BIT)
        info.layout = layout
        info.basePipelineIndex = -1
        var pipeline: VkPipeline?
        try VulkanFailure.check(
            vulkan.function("vkCreateComputePipelines", as: PFN_vkCreateComputePipelines.self)(
                handle, nil, 1, &info, nil, &pipeline),
            "vkCreateComputePipelines")
        return try destroyedLater(pipeline, "vkCreateComputePipelines")
    }

    func graphicsPipeline(vertex: [UInt32], fragment: [UInt32], layout: VkPipelineLayout, colorFormat: VkFormat) throws
        -> VkPipeline
    {
        let stages = [
            try shaderStage(vertex, stage: VK_SHADER_STAGE_VERTEX_BIT),
            try shaderStage(fragment, stage: VK_SHADER_STAGE_FRAGMENT_BIT),
        ]
        var rendering = VkPipelineRenderingCreateInfo()
        rendering.sType = VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO
        rendering.colorAttachmentCount = 1
        rendering.pColorAttachmentFormats = arena.value(colorFormat)
        var vertexInput = VkPipelineVertexInputStateCreateInfo()
        vertexInput.sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO
        var inputAssembly = VkPipelineInputAssemblyStateCreateInfo()
        inputAssembly.sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO
        inputAssembly.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST
        var viewport = VkPipelineViewportStateCreateInfo()
        viewport.sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO
        viewport.viewportCount = 1
        viewport.scissorCount = 1
        var rasterization = VkPipelineRasterizationStateCreateInfo()
        rasterization.sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO
        rasterization.polygonMode = VK_POLYGON_MODE_FILL
        rasterization.cullMode = VK_CULL_MODE_NONE.rawValue
        rasterization.frontFace = VK_FRONT_FACE_COUNTER_CLOCKWISE
        rasterization.lineWidth = 1
        var multisample = VkPipelineMultisampleStateCreateInfo()
        multisample.sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO
        multisample.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT
        var attachment = VkPipelineColorBlendAttachmentState()
        attachment.blendEnable = VK_TRUE
        attachment.srcColorBlendFactor = VK_BLEND_FACTOR_SRC_ALPHA
        attachment.dstColorBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA
        attachment.colorBlendOp = VK_BLEND_OP_ADD
        attachment.srcAlphaBlendFactor = VK_BLEND_FACTOR_ZERO
        attachment.dstAlphaBlendFactor = VK_BLEND_FACTOR_ONE
        attachment.alphaBlendOp = VK_BLEND_OP_ADD
        attachment.colorWriteMask =
            VK_COLOR_COMPONENT_R_BIT.rawValue | VK_COLOR_COMPONENT_G_BIT.rawValue | VK_COLOR_COMPONENT_B_BIT.rawValue
            | VK_COLOR_COMPONENT_A_BIT.rawValue
        var blend = VkPipelineColorBlendStateCreateInfo()
        blend.sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO
        blend.attachmentCount = 1
        blend.pAttachments = arena.value(attachment)
        var dynamic = VkPipelineDynamicStateCreateInfo()
        dynamic.sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO
        dynamic.dynamicStateCount = 2
        dynamic.pDynamicStates = arena.values([VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR])

        var info = VkGraphicsPipelineCreateInfo()
        info.sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO
        info.pNext = UnsafeRawPointer(arena.value(rendering))
        info.stageCount = UInt32(stages.count)
        info.pStages = arena.values(stages)
        info.pVertexInputState = arena.value(vertexInput)
        info.pInputAssemblyState = arena.value(inputAssembly)
        info.pViewportState = arena.value(viewport)
        info.pRasterizationState = arena.value(rasterization)
        info.pMultisampleState = arena.value(multisample)
        info.pColorBlendState = arena.value(blend)
        info.pDynamicState = arena.value(dynamic)
        info.layout = layout
        info.basePipelineIndex = -1
        var pipeline: VkPipeline?
        try VulkanFailure.check(
            vulkan.function("vkCreateGraphicsPipelines", as: PFN_vkCreateGraphicsPipelines.self)(
                handle, nil, 1, &info, nil, &pipeline),
            "vkCreateGraphicsPipelines")
        return try destroyedLater(pipeline, "vkCreateGraphicsPipelines")
    }

    private func destroyedLater(_ pipeline: VkPipeline?, _ creator: String) throws -> VkPipeline {
        guard let pipeline else { throw VulkanFailure.missing(creator) }
        try destroyLater(pipeline, with: "vkDestroyPipeline")
        return pipeline
    }

    func submit(_ record: (VulkanCommands) throws -> Void) throws {
        var allocateInfo = VkCommandBufferAllocateInfo()
        allocateInfo.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO
        allocateInfo.commandPool = commandPool
        allocateInfo.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY
        allocateInfo.commandBufferCount = 1
        var buffer: VkCommandBuffer?
        try VulkanFailure.check(
            vulkan.function("vkAllocateCommandBuffers", as: PFN_vkAllocateCommandBuffers.self)(
                handle, &allocateInfo, &buffer),
            "vkAllocateCommandBuffers")
        guard let buffer else { throw VulkanFailure.missing("a command buffer") }
        var beginInfo = VkCommandBufferBeginInfo()
        beginInfo.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO
        beginInfo.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT.rawValue
        try VulkanFailure.check(
            vulkan.function("vkBeginCommandBuffer", as: PFN_vkBeginCommandBuffer.self)(buffer, &beginInfo),
            "vkBeginCommandBuffer")
        try record(VulkanCommands(vulkan: vulkan, buffer: buffer, arena: arena))
        try VulkanFailure.check(
            vulkan.function("vkEndCommandBuffer", as: PFN_vkEndCommandBuffer.self)(buffer), "vkEndCommandBuffer")

        var fenceInfo = VkFenceCreateInfo()
        fenceInfo.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO
        let fence = try create("vkCreateFence", fenceInfo, destroyWith: "vkDestroyFence")
        var submitInfo = VkSubmitInfo()
        submitInfo.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO
        submitInfo.commandBufferCount = 1
        submitInfo.pCommandBuffers = arena.values([buffer])
        try VulkanFailure.check(
            vulkan.function("vkQueueSubmit", as: PFN_vkQueueSubmit.self)(queue, 1, &submitInfo, fence),
            "vkQueueSubmit")
        let tenSeconds: UInt64 = 10_000_000_000
        try VulkanFailure.check(
            vulkan.function("vkWaitForFences", as: PFN_vkWaitForFences.self)(
                handle, 1, arena.values([fence]), VK_TRUE, tenSeconds),
            "vkWaitForFences")
    }
}

// Swift imports a C array as a homogeneous tuple.
private func elements<Tuple, Element>(of tuple: Tuple, as type: Element.Type, count: Int) -> [Element] {
    withUnsafePointer(to: tuple) {
        $0.withMemoryRebound(to: Element.self, capacity: count) { Array(UnsafeBufferPointer(start: $0, count: count)) }
    }
}

struct VulkanCommands {
    let vulkan: VulkanInstance
    let buffer: VkCommandBuffer
    let arena: VulkanArena

    func readyForRendering(_ image: VkImage) throws {
        try imageBarrier(
            image, from: VK_IMAGE_LAYOUT_UNDEFINED, to: VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
            after: (VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_ACCESS_NONE),
            before: (VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT))
    }

    func renderingVisibleToTheHost(_ image: VkImage) throws {
        try imageBarrier(
            image, from: VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, to: VK_IMAGE_LAYOUT_GENERAL,
            after: (VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT),
            before: (VK_PIPELINE_STAGE_HOST_BIT, VK_ACCESS_HOST_READ_BIT))
    }

    func computeWritesVisibleToTheHost() throws {
        var barrier = VkMemoryBarrier()
        barrier.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER
        barrier.srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT.rawValue
        barrier.dstAccessMask = VK_ACCESS_HOST_READ_BIT.rawValue
        try vulkan.function("vkCmdPipelineBarrier", as: PFN_vkCmdPipelineBarrier.self)(
            buffer, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT.rawValue, VK_PIPELINE_STAGE_HOST_BIT.rawValue, 0, 1, &barrier,
            0, nil, 0, nil)
    }

    private func imageBarrier(
        _ image: VkImage, from oldLayout: VkImageLayout, to newLayout: VkImageLayout,
        after source: (stage: VkPipelineStageFlagBits, access: VkAccessFlagBits),
        before destination: (stage: VkPipelineStageFlagBits, access: VkAccessFlagBits)
    ) throws {
        var barrier = VkImageMemoryBarrier()
        barrier.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER
        barrier.srcAccessMask = source.access.rawValue
        barrier.dstAccessMask = destination.access.rawValue
        barrier.oldLayout = oldLayout
        barrier.newLayout = newLayout
        barrier.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED
        barrier.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED
        barrier.image = image
        barrier.subresourceRange = VulkanDevice.firstColorLevelAndLayer
        try vulkan.function("vkCmdPipelineBarrier", as: PFN_vkCmdPipelineBarrier.self)(
            buffer, source.stage.rawValue, destination.stage.rawValue, 0, 0, nil, 0, nil, 1, &barrier)
    }

    func beginRendering(_ view: VkImageView, width: UInt32, height: UInt32, clear: (Float, Float, Float, Float))
        throws
    {
        var attachment = VkRenderingAttachmentInfo()
        attachment.sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO
        attachment.imageView = view
        attachment.imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL
        attachment.loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR
        attachment.storeOp = VK_ATTACHMENT_STORE_OP_STORE
        attachment.clearValue.color.float32 = clear
        var info = VkRenderingInfo()
        info.sType = VK_STRUCTURE_TYPE_RENDERING_INFO
        info.renderArea = VkRect2D(offset: VkOffset2D(x: 0, y: 0), extent: VkExtent2D(width: width, height: height))
        info.layerCount = 1
        info.colorAttachmentCount = 1
        info.pColorAttachments = arena.value(attachment)
        try vulkan.function("vkCmdBeginRendering", as: PFN_vkCmdBeginRendering.self)(buffer, &info)
    }

    func endRendering() throws {
        try vulkan.function("vkCmdEndRendering", as: PFN_vkCmdEndRendering.self)(buffer)
    }

    func bind(_ pipeline: VkPipeline, at point: VkPipelineBindPoint) throws {
        try vulkan.function("vkCmdBindPipeline", as: PFN_vkCmdBindPipeline.self)(buffer, point, pipeline)
    }

    func bind(_ set: VkDescriptorSet, layout: VkPipelineLayout, at point: VkPipelineBindPoint) throws {
        try vulkan.function("vkCmdBindDescriptorSets", as: PFN_vkCmdBindDescriptorSets.self)(
            buffer, point, layout, 0, 1, arena.values([set]), 0, nil)
    }

    func setViewport(width: Float, height: Float) throws {
        var viewport = VkViewport(x: 0, y: 0, width: width, height: height, minDepth: 0, maxDepth: 1)
        try vulkan.function("vkCmdSetViewport", as: PFN_vkCmdSetViewport.self)(buffer, 0, 1, &viewport)
    }

    func setScissor(x: Int32, y: Int32, width: UInt32, height: UInt32) throws {
        var scissor = VkRect2D(offset: VkOffset2D(x: x, y: y), extent: VkExtent2D(width: width, height: height))
        try vulkan.function("vkCmdSetScissor", as: PFN_vkCmdSetScissor.self)(buffer, 0, 1, &scissor)
    }

    func push(_ values: [Float], layout: VkPipelineLayout, stages: VkShaderStageFlagBits) throws {
        try vulkan.function("vkCmdPushConstants", as: PFN_vkCmdPushConstants.self)(
            buffer, layout, stages.rawValue, 0, UInt32(values.count * MemoryLayout<Float>.size), values)
    }

    func draw(vertices: UInt32) throws {
        try vulkan.function("vkCmdDraw", as: PFN_vkCmdDraw.self)(buffer, vertices, 1, 0, 0)
    }

    func dispatch(groups: UInt32) throws {
        try vulkan.function("vkCmdDispatch", as: PFN_vkCmdDispatch.self)(buffer, groups, 1, 1)
    }
}
