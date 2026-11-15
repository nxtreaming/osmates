import Darwin
import Foundation
import Metal
import Testing

// The driver `make virgl` builds from OSMates' Mesa fork, through the bundled loader. Mesa 26.3.0's KosmicKrisp lacked
// what DXVK and vkd3d-proton need of it here (ADR-0193).
@Suite(.timeLimit(.minutes(1)))
struct KosmicKrispFeatureTests {
    static let hasMetal4 = MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) == true
    static let hasPlacementSparse =
        MTLCreateSystemDefaultDevice().map { $0.supportsFamily(.metal4) && $0.supportsPlacementSparse } == true

    static func bundledDriver() throws -> VulkanFeatures {
        let frameworks = ANGLELibraries.frameworks
        return try VulkanFeatures.ofDriver(
            loader: frameworks.appending(path: "libvulkan.xcframework/macos-arm64/libvulkan.1.dylib"),
            driver: frameworks.appending(
                path: "libvulkan_kosmickrisp.xcframework/macos-arm64/libvulkan_kosmickrisp.dylib"))
    }

    @Test(.enabled(if: KosmicKrispFeatureTests.hasMetal4)) func hasTransformFeedbackAndGeometryShaders() throws {
        let features = try Self.bundledDriver()

        #expect(features.driverID == VulkanFeatures.kosmicKrisp)
        #expect(features.geometryShader)
        #expect(features.transformFeedback && features.geometryStreams)
    }

    @Test(.enabled(if: KosmicKrispFeatureTests.hasMetal4)) func hasPolygonModes() throws {
        let features = try Self.bundledDriver()

        #expect(features.driverID == VulkanFeatures.kosmicKrisp)
        #expect(features.fillModeNonSolid)
    }

    @Test(.enabled(if: KosmicKrispFeatureTests.hasMetal4)) func hasSingleTexelAlignmentForTexelBuffers() throws {
        let features = try Self.bundledDriver()

        #expect(features.driverID == VulkanFeatures.kosmicKrisp)
        #expect(features.storageTexelBufferOffsetSingleTexelAlignment)
        #expect(features.uniformTexelBufferOffsetSingleTexelAlignment)
    }

    @Test(.enabled(if: KosmicKrispFeatureTests.hasPlacementSparse)) func hasSparseResidencyForTiledResources() throws {
        let features = try Self.bundledDriver()

        #expect(features.driverID == VulkanFeatures.kosmicKrisp)
        #expect(features.sparseBinding && features.sparseBindingQueue)
        #expect(features.sparseResidencyBuffer && features.sparseResidencyImage2D && features.sparseResidencyAliased)
        #expect(features.residencyStandard2DBlockShape)
        #expect(!features.residencyAlignedMipSize)
        #expect(features.shaderResourceMinLod)
        // With these two vkd3d-proton gives tiled resources tier 2 and feature level 12_0.
        #expect(features.shaderResourceResidency)
        #expect(features.residencyNonResidentStrict)
    }

    @Test(.enabled(if: KosmicKrispFeatureTests.hasMetal4)) func hasMinMaxFiltering() throws {
        let features = try Self.bundledDriver()

        #expect(features.driverID == VulkanFeatures.kosmicKrisp)
        #expect(features.samplerFilterMinmax)
        #expect(features.filterMinmaxSingleComponentFormats && features.filterMinmaxImageComponentMapping)
    }
}

// The loader's VK_LUNARG_direct_driver_loading in its exclusive mode hands it this one driver, so no manifest or other
// driver on the Mac takes part. The structures are laid out as vulkan_core.h has them on arm64.
struct VulkanFeatures {
    static let kosmicKrisp: UInt32 = 28

    var driverID: UInt32 = 0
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

    typealias GetInstanceProcAddr = @convention(c) (OpaquePointer?, UnsafePointer<CChar>) -> UnsafeRawPointer?
    typealias CreateInstance =
        @convention(c) (UnsafeRawPointer, UnsafeRawPointer?, UnsafeMutablePointer<OpaquePointer?>)
        -> Int32
    typealias DestroyInstance = @convention(c) (OpaquePointer?, UnsafeRawPointer?) -> Void
    typealias EnumeratePhysicalDevices =
        @convention(c) (
            OpaquePointer?, UnsafeMutablePointer<UInt32>, UnsafeMutablePointer<OpaquePointer?>?
        ) -> Int32
    typealias GetPhysicalDeviceChain = @convention(c) (OpaquePointer?, UnsafeMutableRawPointer) -> Void
    typealias GetQueueFamilyProperties =
        @convention(c) (OpaquePointer?, UnsafeMutablePointer<UInt32>, UnsafeMutableRawPointer?) -> Void

    enum Failure: Error, CustomStringConvertible {
        case open(String)
        case missing(String)
        case result(String, Int32)

        var description: String {
            switch self {
            case .open(let message): "dlopen: \(message)"
            case .missing(let name): "no \(name)"
            case .result(let call, let code): "\(call) returned \(code)"
            }
        }
    }

    static func ofDriver(loader: URL, driver: URL) throws -> VulkanFeatures {
        guard let loaderHandle = dlopen(loader.path, RTLD_NOW | RTLD_LOCAL) else {
            throw Failure.open(String(cString: dlerror()))
        }
        guard let driverHandle = dlopen(driver.path, RTLD_NOW | RTLD_LOCAL) else {
            throw Failure.open(String(cString: dlerror()))
        }
        guard let loaderProcAddress = dlsym(loaderHandle, "vkGetInstanceProcAddr") else {
            throw Failure.missing("vkGetInstanceProcAddr")
        }
        guard let driverProcAddress = dlsym(driverHandle, "vk_icdGetInstanceProcAddr") else {
            throw Failure.missing("vk_icdGetInstanceProcAddr")
        }
        let procAddress = unsafeBitCast(loaderProcAddress, to: GetInstanceProcAddr.self)
        func function<F>(_ instance: OpaquePointer?, _ name: String, as type: F.Type) throws -> F {
            guard let address = procAddress(instance, name) else { throw Failure.missing(name) }
            return unsafeBitCast(address, to: type)
        }

        let memory = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 16)
        defer { memory.deallocate() }
        memory.initializeMemory(as: UInt8.self, repeating: 0, count: 4096)
        let extensionName = strdup("VK_LUNARG_direct_driver_loading")
        defer { free(extensionName) }
        let extensionNames = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: 1)
        defer { extensionNames.deallocate() }
        extensionNames.initialize(to: extensionName)

        // VkApplicationInfo at 0: Vulkan 1.3, as DXVK asks.
        let application = memory
        application.storeBytes(of: 0, as: Int32.self)
        application.storeBytes(of: (1 << 22) | (3 << 12), toByteOffset: 44, as: UInt32.self)
        // VkDirectDriverLoadingInfoLUNARG at 64.
        let driverInfo = memory + 64
        driverInfo.storeBytes(of: 1_000_459_000, as: Int32.self)
        driverInfo.storeBytes(of: driverProcAddress, toByteOffset: 24, as: UnsafeMutableRawPointer.self)
        // VkDirectDriverLoadingListLUNARG at 128, exclusive mode 0, one driver.
        let driverList = memory + 128
        driverList.storeBytes(of: 1_000_459_001, as: Int32.self)
        driverList.storeBytes(of: 1, toByteOffset: 20, as: UInt32.self)
        driverList.storeBytes(of: UnsafeRawPointer(driverInfo), toByteOffset: 24, as: UnsafeRawPointer.self)
        // VkInstanceCreateInfo at 192.
        let createInfo = memory + 192
        createInfo.storeBytes(of: 1, as: Int32.self)
        createInfo.storeBytes(of: UnsafeRawPointer(driverList), toByteOffset: 8, as: UnsafeRawPointer.self)
        createInfo.storeBytes(of: UnsafeRawPointer(application), toByteOffset: 24, as: UnsafeRawPointer.self)
        createInfo.storeBytes(of: 1, toByteOffset: 48, as: UInt32.self)
        createInfo.storeBytes(of: UnsafeRawPointer(extensionNames), toByteOffset: 56, as: UnsafeRawPointer.self)

        let createInstance = try function(nil, "vkCreateInstance", as: CreateInstance.self)
        var instance: OpaquePointer?
        let created = createInstance(createInfo, nil, &instance)
        guard created == 0, let instance else { throw Failure.result("vkCreateInstance", created) }
        let destroyInstance = try function(instance, "vkDestroyInstance", as: DestroyInstance.self)
        defer { destroyInstance(instance, nil) }

        let enumerate = try function(instance, "vkEnumeratePhysicalDevices", as: EnumeratePhysicalDevices.self)
        var count: UInt32 = 1
        var device: OpaquePointer?
        let enumerated = enumerate(instance, &count, &device)
        guard enumerated >= 0, count == 1, let device else {
            throw Failure.result("vkEnumeratePhysicalDevices", enumerated)
        }

        // VkPhysicalDeviceFeatures2 at 256, then the transform feedback features at 512 and
        // VkPhysicalDeviceVulkan12Features at 576.
        let features = memory + 256
        let transformFeedback = memory + 512
        let vulkan12 = memory + 576
        features.storeBytes(of: 1_000_059_000, as: Int32.self)
        features.storeBytes(of: UnsafeRawPointer(transformFeedback), toByteOffset: 8, as: UnsafeRawPointer.self)
        transformFeedback.storeBytes(of: 1_000_028_000, as: Int32.self)
        transformFeedback.storeBytes(of: UnsafeRawPointer(vulkan12), toByteOffset: 8, as: UnsafeRawPointer.self)
        vulkan12.storeBytes(of: 51, as: Int32.self)
        try function(instance, "vkGetPhysicalDeviceFeatures2", as: GetPhysicalDeviceChain.self)(device, features)
        // VkPhysicalDeviceProperties2 at 1024, then VkPhysicalDeviceDriverProperties at 3072,
        // VkPhysicalDeviceVulkan13Properties at 2048 and VkPhysicalDeviceSamplerFilterMinmaxProperties at 3712.
        let properties = memory + 1024
        let driverProperties = memory + 3072
        let vulkan13 = memory + 2048
        let minmax = memory + 3712
        properties.storeBytes(of: 1_000_059_001, as: Int32.self)
        properties.storeBytes(of: UnsafeRawPointer(driverProperties), toByteOffset: 8, as: UnsafeRawPointer.self)
        driverProperties.storeBytes(of: 1_000_196_000, as: Int32.self)
        driverProperties.storeBytes(of: UnsafeRawPointer(vulkan13), toByteOffset: 8, as: UnsafeRawPointer.self)
        vulkan13.storeBytes(of: 54, as: Int32.self)
        vulkan13.storeBytes(of: UnsafeRawPointer(minmax), toByteOffset: 8, as: UnsafeRawPointer.self)
        minmax.storeBytes(of: 1_000_130_000, as: Int32.self)
        try function(instance, "vkGetPhysicalDeviceProperties2", as: GetPhysicalDeviceChain.self)(device, properties)
        // Up to eight VkQueueFamilyProperties at 3840.
        let families = memory + 3840
        var familyCount: UInt32 = 8
        try function(instance, "vkGetPhysicalDeviceQueueFamilyProperties", as: GetQueueFamilyProperties.self)(
            device, &familyCount, families)
        let sparseBindingBit: UInt32 = 0x8
        let sparseBindingQueue = (0..<Int(min(familyCount, 8))).contains {
            families.load(fromByteOffset: $0 * 24, as: UInt32.self) & sparseBindingBit != 0
        }

        func bool(_ base: UnsafeMutableRawPointer, _ offset: Int) -> Bool {
            base.load(fromByteOffset: offset, as: UInt32.self) != 0
        }
        // offsetof on arm64 from vulkan_core.h, plus 16 for the sType and pNext of VkPhysicalDeviceFeatures2 and
        // VkPhysicalDeviceProperties2.
        return VulkanFeatures(
            driverID: driverProperties.load(fromByteOffset: 16, as: UInt32.self),
            geometryShader: bool(features, 16 + 16), fillModeNonSolid: bool(features, 16 + 52),
            transformFeedback: bool(transformFeedback, 16), geometryStreams: bool(transformFeedback, 20),
            storageTexelBufferOffsetSingleTexelAlignment: bool(vulkan13, 184),
            uniformTexelBufferOffsetSingleTexelAlignment: bool(vulkan13, 200),
            sparseBinding: bool(features, 16 + 176), sparseBindingQueue: sparseBindingQueue,
            sparseResidencyBuffer: bool(features, 16 + 180), sparseResidencyImage2D: bool(features, 16 + 184),
            sparseResidencyAliased: bool(features, 16 + 208), shaderResourceMinLod: bool(features, 16 + 172),
            shaderResourceResidency: bool(features, 16 + 168),
            residencyStandard2DBlockShape: bool(properties, 16 + 800),
            residencyAlignedMipSize: bool(properties, 16 + 800 + 12),
            residencyNonResidentStrict: bool(properties, 16 + 800 + 16),
            samplerFilterMinmax: bool(vulkan12, 136),
            filterMinmaxSingleComponentFormats: bool(minmax, 16), filterMinmaxImageComponentMapping: bool(minmax, 20))
    }
}
