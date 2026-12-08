import CVulkan
import Darwin
import Testing

// A Windows 3D driver's Direct3D driver imports its primaries and shared surfaces into Venus with
// VK_EXT_image_drm_format_modifier, at the linear layout of the host's texture of them, in the shared memory the
// renderer imports as host memory (ADR-0193 point 11).
extension KosmicKrispFeatureTests {
    static let linearModifier: UInt64 = 0

    @Test(.enabled(if: KosmicKrispFeatureTests.hasMetal4)) func offersTheLinearModifierOnly() throws {
        let vulkan = try VulkanInstance.bundledKosmicKrisp()
        let formatProperties = try vulkan.function(
            "vkGetPhysicalDeviceFormatProperties2", as: PFN_vkGetPhysicalDeviceFormatProperties2.self)
        func modifiers(_ format: VkFormat) -> [VkDrmFormatModifierProperties2EXT] {
            var list = VkDrmFormatModifierPropertiesList2EXT()
            list.sType = VK_STRUCTURE_TYPE_DRM_FORMAT_MODIFIER_PROPERTIES_LIST_2_EXT
            var properties = VkFormatProperties2()
            properties.sType = VK_STRUCTURE_TYPE_FORMAT_PROPERTIES_2
            withUnsafeMutablePointer(to: &list) { pointer in
                properties.pNext = UnsafeMutableRawPointer(pointer)
                formatProperties(vulkan.physicalDevice, format, &properties)
            }
            var entries = [VkDrmFormatModifierProperties2EXT](
                repeating: VkDrmFormatModifierProperties2EXT(), count: Int(list.drmFormatModifierCount))
            entries.withUnsafeMutableBufferPointer { buffer in
                list.pDrmFormatModifierProperties = buffer.baseAddress
                withUnsafeMutablePointer(to: &list) { pointer in
                    properties.pNext = UnsafeMutableRawPointer(pointer)
                    formatProperties(vulkan.physicalDevice, format, &properties)
                }
            }
            return entries
        }

        for format in [VK_FORMAT_B8G8R8A8_UNORM, VK_FORMAT_R8G8B8A8_UNORM, VK_FORMAT_A2B10G10R10_UNORM_PACK32] {
            let entries = modifiers(format)
            #expect(entries.count == 1 && entries.first?.drmFormatModifier == Self.linearModifier, "\(format)")
            #expect(entries.first?.drmFormatModifierPlaneCount == 1)
            let features = entries.first?.drmFormatModifierTilingFeatures ?? 0
            let wanted =
                VK_FORMAT_FEATURE_2_COLOR_ATTACHMENT_BIT | VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_BIT
                | VK_FORMAT_FEATURE_2_TRANSFER_DST_BIT
            #expect(features & wanted == wanted, "\(format)")
        }
        #expect(modifiers(VK_FORMAT_D32_SFLOAT).isEmpty, "no linear depth")
        #expect(modifiers(VK_FORMAT_BC1_RGBA_UNORM_BLOCK).isEmpty, "no linear compression")
        #expect(modifiers(VK_FORMAT_G8_B8R8_2PLANE_420_UNORM).isEmpty, "one plane alone")

        let imageProperties = try vulkan.function(
            "vkGetPhysicalDeviceImageFormatProperties2", as: PFN_vkGetPhysicalDeviceImageFormatProperties2.self)
        func query(modifier: UInt64) -> (VkResult, VkExternalMemoryFeatureFlags, UInt32) {
            let arena = VulkanArena()
            var modifierInfo = VkPhysicalDeviceImageDrmFormatModifierInfoEXT()
            modifierInfo.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_DRM_FORMAT_MODIFIER_INFO_EXT
            modifierInfo.drmFormatModifier = modifier
            var external = VkPhysicalDeviceExternalImageFormatInfo()
            external.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO
            external.pNext = UnsafeRawPointer(arena.value(modifierInfo))
            external.handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT
            var info = VkPhysicalDeviceImageFormatInfo2()
            info.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_FORMAT_INFO_2
            info.pNext = UnsafeRawPointer(arena.value(external))
            info.format = VK_FORMAT_B8G8R8A8_UNORM
            info.type = VK_IMAGE_TYPE_2D
            info.tiling = VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT
            info.usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT.rawValue | VK_IMAGE_USAGE_SAMPLED_BIT.rawValue
            var externalProperties = VkExternalImageFormatProperties()
            externalProperties.sType = VK_STRUCTURE_TYPE_EXTERNAL_IMAGE_FORMAT_PROPERTIES
            var properties = VkImageFormatProperties2()
            properties.sType = VK_STRUCTURE_TYPE_IMAGE_FORMAT_PROPERTIES_2
            let result = withUnsafeMutablePointer(to: &externalProperties) { pointer in
                properties.pNext = UnsafeMutableRawPointer(pointer)
                return imageProperties(vulkan.physicalDevice, &info, &properties)
            }
            return (
                result, externalProperties.externalMemoryProperties.externalMemoryFeatures,
                properties.imageFormatProperties.maxMipLevels
            )
        }
        let linear = query(modifier: Self.linearModifier)
        #expect(linear.0 == VK_SUCCESS && linear.2 == 1)
        #expect(linear.1 & VK_EXTERNAL_MEMORY_FEATURE_IMPORTABLE_BIT.rawValue != 0, "in host memory")
        #expect(query(modifier: 0x0100_0000_0000_0001).0 == VK_ERROR_FORMAT_NOT_SUPPORTED, "a tiled modifier")
    }

    // At an offset and a row pitch the image is given, in memory of the host's, around which nothing changes.
    @Test(.enabled(if: KosmicKrispFeatureTests.hasMetal4)) func rendersALinearModifierImageAtItsLayout() throws {
        let (width, height, pitch, offset) = (60, 32, 256, 4096)
        let size = 16384
        let memory = try #require(
            mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0).flatMap {
                $0 == MAP_FAILED ? nil : $0
            })
        defer { munmap(memory, size) }
        memory.initializeMemory(as: UInt8.self, repeating: 0xA5, count: size)

        try {
            let device = try VulkanDevice(
                VulkanInstance.bundledKosmicKrisp(),
                extensions: ["VK_EXT_image_drm_format_modifier", "VK_EXT_external_memory_host"])
            let vulkan = device.vulkan
            let createImage = try vulkan.function("vkCreateImage", as: PFN_vkCreateImage.self)
            let destroyImage = try vulkan.function("vkDestroyImage", as: PFN_vkDestroyImage.self)
            func image(modifier: UInt64 = 0, pitch: Int, offset: Int) -> (VkResult, VkImage?) {
                let arena = VulkanArena()
                var explicit = VkImageDrmFormatModifierExplicitCreateInfoEXT()
                explicit.sType = VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_EXPLICIT_CREATE_INFO_EXT
                explicit.drmFormatModifier = modifier
                explicit.drmFormatModifierPlaneCount = 1
                explicit.pPlaneLayouts = arena.value(
                    VkSubresourceLayout(
                        offset: VkDeviceSize(offset), size: 0, rowPitch: VkDeviceSize(pitch), arrayPitch: 0,
                        depthPitch: 0))
                var external = VkExternalMemoryImageCreateInfo()
                external.sType = VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO
                external.pNext = UnsafeRawPointer(arena.value(explicit))
                external.handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT.rawValue
                var info = VkImageCreateInfo()
                info.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO
                info.pNext = UnsafeRawPointer(arena.value(external))
                info.imageType = VK_IMAGE_TYPE_2D
                info.format = VK_FORMAT_B8G8R8A8_UNORM
                info.extent = VkExtent3D(width: UInt32(width), height: UInt32(height), depth: 1)
                info.mipLevels = 1
                info.arrayLayers = 1
                info.samples = VK_SAMPLE_COUNT_1_BIT
                info.tiling = VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT
                info.usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT.rawValue | VK_IMAGE_USAGE_SAMPLED_BIT.rawValue
                info.sharingMode = VK_SHARING_MODE_EXCLUSIVE
                info.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED
                var image: VkImage?
                let result = createImage(device.handle, &info, nil, &image)
                return (result, image)
            }

            // Rows Metal cannot take, rows shorter than the image's, and a modifier it does not have.
            let refused = VK_ERROR_INVALID_DRM_FORMAT_MODIFIER_PLANE_LAYOUT_EXT
            #expect(image(pitch: 250, offset: offset).0 == refused, "not a multiple of the row alignment")
            #expect(image(pitch: 128, offset: offset).0 == refused, "shorter than a row")
            #expect(image(pitch: pitch, offset: 4097).0 == refused, "an offset off the row alignment")
            #expect(image(modifier: 0x0100_0000_0000_0001, pitch: pitch, offset: offset).0 == refused)

            let (created, made) = image(pitch: pitch, offset: offset)
            let target = try #require(made, "\(created)")
            defer { destroyImage(device.handle, target, nil) }
            var requirements = VkMemoryRequirements()
            try vulkan.function("vkGetImageMemoryRequirements", as: PFN_vkGetImageMemoryRequirements.self)(
                device.handle, target, &requirements)
            #expect(requirements.size >= VkDeviceSize(offset + pitch * height) && requirements.size <= size)

            var hostPointer = VkImportMemoryHostPointerInfoEXT()
            hostPointer.sType = VK_STRUCTURE_TYPE_IMPORT_MEMORY_HOST_POINTER_INFO_EXT
            hostPointer.handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT
            hostPointer.pHostPointer = memory
            var allocateInfo = VkMemoryAllocateInfo()
            allocateInfo.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO
            allocateInfo.allocationSize = VkDeviceSize(size)
            allocateInfo.memoryTypeIndex = UInt32(requirements.memoryTypeBits.trailingZeroBitCount)
            let arena = VulkanArena()
            allocateInfo.pNext = UnsafeRawPointer(arena.value(hostPointer))
            let imported = try device.create("vkAllocateMemory", allocateInfo, destroyWith: "vkFreeMemory")
            try VulkanFailure.check(
                vulkan.function("vkBindImageMemory", as: PFN_vkBindImageMemory.self)(
                    device.handle, target, imported, 0),
                "vkBindImageMemory")

            var subresource = VkImageSubresource(
                aspectMask: VK_IMAGE_ASPECT_MEMORY_PLANE_0_BIT_EXT.rawValue, mipLevel: 0, arrayLayer: 0)
            var layout = VkSubresourceLayout()
            try vulkan.function("vkGetImageSubresourceLayout", as: PFN_vkGetImageSubresourceLayout.self)(
                device.handle, target, &subresource, &layout)
            #expect(layout.offset == VkDeviceSize(offset) && layout.rowPitch == VkDeviceSize(pitch))
            var modifier = VkImageDrmFormatModifierPropertiesEXT()
            modifier.sType = VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_PROPERTIES_EXT
            modifier.drmFormatModifier = 0xFFFF
            try VulkanFailure.check(
                vulkan.function(
                    "vkGetImageDrmFormatModifierPropertiesEXT", as: PFN_vkGetImageDrmFormatModifierPropertiesEXT.self)(
                        device.handle, target, &modifier),
                "vkGetImageDrmFormatModifierPropertiesEXT")
            #expect(modifier.drmFormatModifier == Self.linearModifier)

            var viewInfo = VkImageViewCreateInfo()
            viewInfo.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO
            viewInfo.image = target
            viewInfo.viewType = VK_IMAGE_VIEW_TYPE_2D
            viewInfo.format = VK_FORMAT_B8G8R8A8_UNORM
            viewInfo.subresourceRange = VulkanDevice.firstColorLevelAndLayer
            let view = try device.create("vkCreateImageView", viewInfo, destroyWith: "vkDestroyImageView")
            try device.submit { commands in
                try commands.readyForRendering(target)
                try commands.beginRendering(view, width: UInt32(width), height: UInt32(height), clear: (1, 0, 0, 1))
                try commands.endRendering()
                try commands.renderingVisibleToTheHost(target)
            }
        }()

        let red: [UInt8] = [0, 0, 255, 255]
        var wrong = 0
        var around = 0
        for byte in 0..<size {
            let value = memory.load(fromByteOffset: byte, as: UInt8.self)
            let row = (byte - offset) / pitch
            let column = (byte - offset) % pitch
            if byte >= offset && row < height && column < width * 4 {
                if value != red[column % 4] { wrong += 1 }
            } else if value != 0xA5 {
                around += 1
            }
        }
        #expect(wrong == 0, "\(wrong) bytes of the image are not red")
        #expect(around == 0, "\(around) bytes outside its rows changed")
    }
}
