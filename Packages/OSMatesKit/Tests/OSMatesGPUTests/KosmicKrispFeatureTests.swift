import CVulkan
import Metal
import Testing

// Mesa 26.3.0's KosmicKrisp lacked what DXVK and vkd3d-proton need of it (ADR-0193).
@Suite(.timeLimit(.minutes(1)))
struct KosmicKrispFeatureTests {
    static let hasMetal4 = MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) == true
    static let hasPlacementSparse =
        MTLCreateSystemDefaultDevice().map { $0.supportsFamily(.metal4) && $0.supportsPlacementSparse } == true

    static func bundledDriver() throws -> VulkanFeatures {
        try VulkanFeatures.of(VulkanInstance.bundledKosmicKrisp())
    }

    @Test(.enabled(if: KosmicKrispFeatureTests.hasMetal4)) func hasTransformFeedbackAndGeometryShaders() throws {
        let features = try Self.bundledDriver()

        #expect(features.driverID == VK_DRIVER_ID_MESA_KOSMICKRISP)
        #expect(features.geometryShader)
        #expect(features.transformFeedback && features.geometryStreams)
    }

    @Test(.enabled(if: KosmicKrispFeatureTests.hasMetal4)) func hasPolygonModes() throws {
        let features = try Self.bundledDriver()

        #expect(features.driverID == VK_DRIVER_ID_MESA_KOSMICKRISP)
        #expect(features.fillModeNonSolid)
    }

    @Test(.enabled(if: KosmicKrispFeatureTests.hasMetal4)) func hasSingleTexelAlignmentForTexelBuffers() throws {
        let features = try Self.bundledDriver()

        #expect(features.driverID == VK_DRIVER_ID_MESA_KOSMICKRISP)
        #expect(features.storageTexelBufferOffsetSingleTexelAlignment)
        #expect(features.uniformTexelBufferOffsetSingleTexelAlignment)
    }

    @Test(.enabled(if: KosmicKrispFeatureTests.hasPlacementSparse)) func hasSparseResidencyForTiledResources() throws {
        let features = try Self.bundledDriver()

        #expect(features.driverID == VK_DRIVER_ID_MESA_KOSMICKRISP)
        #expect(features.sparseBinding && features.sparseBindingQueue)
        #expect(features.sparseResidencyBuffer && features.sparseResidencyImage2D && features.sparseResidencyAliased)
        #expect(features.residencyStandard2DBlockShape)
        #expect(!features.residencyAlignedMipSize)
        #expect(features.shaderResourceMinLod)
        // With these two vkd3d-proton gives tiled resources tier 2 and feature level 12_0.
        #expect(features.shaderResourceResidency)
        #expect(features.residencyNonResidentStrict)
    }

    // The driver emulates these in the shader, so its drirc gives them to DXVK, vkd3d-proton and Zink alone.
    @Test(.enabled(if: KosmicKrispFeatureTests.hasMetal4), arguments: ["DXVK", "vkd3d", "mesa zink"])
    func givesTranslationLayersBorderColoursAndViewMinLOD(engine: String) throws {
        let features = try VulkanFeatures.of(VulkanInstance.bundledKosmicKrisp(engine: engine))

        #expect(features.customBorderColors && features.customBorderColorWithoutFormat)
        #expect(features.borderColorSwizzle)
        #expect(features.imageViewMinLod)
    }

    @Test(.enabled(if: KosmicKrispFeatureTests.hasMetal4)) func keepsEmulatedBorderColoursFromOtherApps() throws {
        let features = try Self.bundledDriver()

        #expect(!features.customBorderColors)
        #expect(!features.borderColorSwizzle)
    }

    // vkd3d-proton binds pipelines to render passes whose attachments differ from the pipeline's, as Direct3D 12 does.
    @Test(.enabled(if: KosmicKrispFeatureTests.hasMetal4)) func hasUnusedAttachments() throws {
        #expect(try Self.bundledDriver().dynamicRenderingUnusedAttachments)
    }

    @Test(.enabled(if: KosmicKrispFeatureTests.hasMetal4)) func hasMinMaxFiltering() throws {
        let features = try Self.bundledDriver()

        #expect(features.driverID == VK_DRIVER_ID_MESA_KOSMICKRISP)
        #expect(features.samplerFilterMinmax)
        #expect(features.filterMinmaxSingleComponentFormats && features.filterMinmaxImageComponentMapping)
    }
}

struct VulkanFeatures {
    var driverID = VkDriverId(0)
    var geometryShader = false
    var fillModeNonSolid = false
    var transformFeedback = false
    var geometryStreams = false
    var storageTexelBufferOffsetSingleTexelAlignment = false
    var uniformTexelBufferOffsetSingleTexelAlignment = false
    var sparseBinding = false
    var sparseBindingQueue = false
    var sparseResidencyBuffer = false
    var sparseResidencyImage2D = false
    var sparseResidencyAliased = false
    var shaderResourceMinLod = false
    var shaderResourceResidency = false
    var residencyStandard2DBlockShape = false
    var residencyAlignedMipSize = false
    var residencyNonResidentStrict = false
    var samplerFilterMinmax = false
    var filterMinmaxSingleComponentFormats = false
    var filterMinmaxImageComponentMapping = false
    var customBorderColors = false
    var customBorderColorWithoutFormat = false
    var borderColorSwizzle = false
    var imageViewMinLod = false
    var dynamicRenderingUnusedAttachments = false

    static func of(_ vulkan: VulkanInstance) throws -> VulkanFeatures {
        let device = vulkan.physicalDevice
        let arena = VulkanArena()
        defer { withExtendedLifetime(arena) {} }

        let customBorder = arena.output(VkPhysicalDeviceCustomBorderColorFeaturesEXT())
        customBorder.pointee.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_CUSTOM_BORDER_COLOR_FEATURES_EXT
        let borderSwizzle = arena.output(VkPhysicalDeviceBorderColorSwizzleFeaturesEXT())
        borderSwizzle.pointee.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_BORDER_COLOR_SWIZZLE_FEATURES_EXT
        borderSwizzle.pointee.pNext = UnsafeMutableRawPointer(customBorder)
        let minLod = arena.output(VkPhysicalDeviceImageViewMinLodFeaturesEXT())
        minLod.pointee.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_VIEW_MIN_LOD_FEATURES_EXT
        minLod.pointee.pNext = UnsafeMutableRawPointer(borderSwizzle)
        let unusedAttachments = arena.output(VkPhysicalDeviceDynamicRenderingUnusedAttachmentsFeaturesEXT())
        unusedAttachments.pointee.sType =
            VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DYNAMIC_RENDERING_UNUSED_ATTACHMENTS_FEATURES_EXT
        unusedAttachments.pointee.pNext = UnsafeMutableRawPointer(minLod)
        let vulkan12 = arena.output(VkPhysicalDeviceVulkan12Features())
        vulkan12.pointee.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES
        vulkan12.pointee.pNext = UnsafeMutableRawPointer(unusedAttachments)
        let transformFeedback = arena.output(VkPhysicalDeviceTransformFeedbackFeaturesEXT())
        transformFeedback.pointee.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TRANSFORM_FEEDBACK_FEATURES_EXT
        transformFeedback.pointee.pNext = UnsafeMutableRawPointer(vulkan12)
        var features = VkPhysicalDeviceFeatures2()
        features.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2
        features.pNext = UnsafeMutableRawPointer(transformFeedback)
        try vulkan.function("vkGetPhysicalDeviceFeatures2", as: PFN_vkGetPhysicalDeviceFeatures2.self)(
            device, &features)

        let minmax = arena.output(VkPhysicalDeviceSamplerFilterMinmaxProperties())
        minmax.pointee.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SAMPLER_FILTER_MINMAX_PROPERTIES
        let vulkan13 = arena.output(VkPhysicalDeviceVulkan13Properties())
        vulkan13.pointee.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_PROPERTIES
        vulkan13.pointee.pNext = UnsafeMutableRawPointer(minmax)
        let driver = arena.output(VkPhysicalDeviceDriverProperties())
        driver.pointee.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES
        driver.pointee.pNext = UnsafeMutableRawPointer(vulkan13)
        var properties = VkPhysicalDeviceProperties2()
        properties.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2
        properties.pNext = UnsafeMutableRawPointer(driver)
        try vulkan.function("vkGetPhysicalDeviceProperties2", as: PFN_vkGetPhysicalDeviceProperties2.self)(
            device, &properties)

        var familyCount: UInt32 = 8
        var families = [VkQueueFamilyProperties](repeating: VkQueueFamilyProperties(), count: 8)
        try vulkan.function(
            "vkGetPhysicalDeviceQueueFamilyProperties", as: PFN_vkGetPhysicalDeviceQueueFamilyProperties.self)(
                device, &familyCount, &families)

        func on(_ value: VkBool32) -> Bool { value != VK_FALSE }
        let core = features.features
        let sparse = properties.properties.sparseProperties
        return VulkanFeatures(
            driverID: driver.pointee.driverID,
            geometryShader: on(core.geometryShader), fillModeNonSolid: on(core.fillModeNonSolid),
            transformFeedback: on(transformFeedback.pointee.transformFeedback),
            geometryStreams: on(transformFeedback.pointee.geometryStreams),
            storageTexelBufferOffsetSingleTexelAlignment: on(
                vulkan13.pointee.storageTexelBufferOffsetSingleTexelAlignment),
            uniformTexelBufferOffsetSingleTexelAlignment: on(
                vulkan13.pointee.uniformTexelBufferOffsetSingleTexelAlignment),
            sparseBinding: on(core.sparseBinding),
            sparseBindingQueue: families.prefix(Int(familyCount)).contains {
                $0.queueFlags & VK_QUEUE_SPARSE_BINDING_BIT.rawValue != 0
            },
            sparseResidencyBuffer: on(core.sparseResidencyBuffer),
            sparseResidencyImage2D: on(core.sparseResidencyImage2D),
            sparseResidencyAliased: on(core.sparseResidencyAliased),
            shaderResourceMinLod: on(core.shaderResourceMinLod),
            shaderResourceResidency: on(core.shaderResourceResidency),
            residencyStandard2DBlockShape: on(sparse.residencyStandard2DBlockShape),
            residencyAlignedMipSize: on(sparse.residencyAlignedMipSize),
            residencyNonResidentStrict: on(sparse.residencyNonResidentStrict),
            samplerFilterMinmax: on(vulkan12.pointee.samplerFilterMinmax),
            filterMinmaxSingleComponentFormats: on(minmax.pointee.filterMinmaxSingleComponentFormats),
            filterMinmaxImageComponentMapping: on(minmax.pointee.filterMinmaxImageComponentMapping),
            customBorderColors: on(customBorder.pointee.customBorderColors),
            customBorderColorWithoutFormat: on(customBorder.pointee.customBorderColorWithoutFormat),
            borderColorSwizzle: on(borderSwizzle.pointee.borderColorSwizzle),
            imageViewMinLod: on(minLod.pointee.minLod),
            dynamicRenderingUnusedAttachments: on(unusedAttachments.pointee.dynamicRenderingUnusedAttachments))
    }
}
