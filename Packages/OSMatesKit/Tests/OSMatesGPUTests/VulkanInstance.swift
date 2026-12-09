import CVulkan
import Darwin
import Foundation

// Exclusive direct driver loading: no manifest or other driver on the Mac takes part.
final class VulkanInstance {
    let handle: VkInstance
    let physicalDevice: VkPhysicalDevice
    private let procAddress: PFN_vkGetInstanceProcAddr

    // The engine name is what the driver's drirc entries match on.
    static func bundledKosmicKrisp(engine: String? = nil) throws -> VulkanInstance {
        let frameworks = ANGLELibraries.frameworks
        return try VulkanInstance(
            loader: frameworks.appending(path: "libvulkan.xcframework/macos-arm64/libvulkan.1.dylib"),
            driver: frameworks.appending(
                path: "libvulkan_kosmickrisp.xcframework/macos-arm64/libvulkan_kosmickrisp.dylib"),
            engine: engine)
    }

    init(loader: URL, driver: URL, engine: String? = nil) throws {
        guard let loaderHandle = dlopen(loader.path, RTLD_NOW | RTLD_LOCAL) else {
            throw VulkanFailure.open(String(cString: dlerror()))
        }
        guard let driverHandle = dlopen(driver.path, RTLD_NOW | RTLD_LOCAL) else {
            throw VulkanFailure.open(String(cString: dlerror()))
        }
        guard let loaderProcAddress = dlsym(loaderHandle, "vkGetInstanceProcAddr") else {
            throw VulkanFailure.missing("vkGetInstanceProcAddr")
        }
        guard let driverProcAddress = dlsym(driverHandle, "vk_icdGetInstanceProcAddr") else {
            throw VulkanFailure.missing("vk_icdGetInstanceProcAddr")
        }
        let procAddress = unsafeBitCast(loaderProcAddress, to: PFN_vkGetInstanceProcAddr.self)
        self.procAddress = procAddress

        let arena = VulkanArena()
        var application = VkApplicationInfo()
        application.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO
        // Vulkan 1.3, as DXVK asks.
        application.apiVersion = (1 << 22) | (3 << 12)
        if let engine { application.pEngineName = arena.string(engine) }
        var driverInfo = VkDirectDriverLoadingInfoLUNARG()
        driverInfo.sType = VK_STRUCTURE_TYPE_DIRECT_DRIVER_LOADING_INFO_LUNARG
        driverInfo.pfnGetInstanceProcAddr = unsafeBitCast(driverProcAddress, to: PFN_vkGetInstanceProcAddrLUNARG.self)
        var driverList = VkDirectDriverLoadingListLUNARG()
        driverList.sType = VK_STRUCTURE_TYPE_DIRECT_DRIVER_LOADING_LIST_LUNARG
        driverList.mode = VK_DIRECT_DRIVER_LOADING_MODE_EXCLUSIVE_LUNARG
        driverList.driverCount = 1
        driverList.pDrivers = arena.value(driverInfo)
        var createInfo = VkInstanceCreateInfo()
        createInfo.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO
        createInfo.pNext = UnsafeRawPointer(arena.value(driverList))
        createInfo.pApplicationInfo = arena.value(application)
        createInfo.enabledExtensionCount = 1
        let extensionName = arena.string(VK_LUNARG_DIRECT_DRIVER_LOADING_EXTENSION_NAME)
        createInfo.ppEnabledExtensionNames = arena.values([extensionName])

        guard let create = procAddress(nil, "vkCreateInstance") else { throw VulkanFailure.missing("vkCreateInstance") }
        var instance: VkInstance?
        let created = withExtendedLifetime(arena) {
            unsafeBitCast(create, to: PFN_vkCreateInstance.self)(&createInfo, nil, &instance)
        }
        try VulkanFailure.check(created, "vkCreateInstance")
        guard let instance else { throw VulkanFailure.missing("an instance") }
        handle = instance

        let enumerate = try Self.function(
            procAddress, instance, "vkEnumeratePhysicalDevices", PFN_vkEnumeratePhysicalDevices.self)
        var count: UInt32 = 1
        var device: VkPhysicalDevice?
        let enumerated = enumerate(instance, &count, &device)
        guard enumerated.rawValue >= 0, count == 1, let device else {
            try Self.function(procAddress, instance, "vkDestroyInstance", PFN_vkDestroyInstance.self)(instance, nil)
            throw VulkanFailure.result("vkEnumeratePhysicalDevices", enumerated.rawValue)
        }
        physicalDevice = device
    }

    deinit {
        if let destroy = procAddress(handle, "vkDestroyInstance") {
            unsafeBitCast(destroy, to: PFN_vkDestroyInstance.self)(handle, nil)
        }
    }

    // The loader's trampolines dispatch device functions to the driver, so this finds those too.
    func function<F>(_ name: String, as type: F.Type) throws -> F {
        try Self.function(procAddress, handle, name, type)
    }

    private static func function<F>(
        _ procAddress: PFN_vkGetInstanceProcAddr, _ instance: VkInstance, _ name: String, _ type: F.Type
    ) throws -> F {
        guard let address = procAddress(instance, name) else { throw VulkanFailure.missing(name) }
        return unsafeBitCast(address, to: type)
    }
}

enum VulkanFailure: Error, CustomStringConvertible {
    case open(String)
    case missing(String)
    case result(String, Int32)
    case noMemoryType

    var description: String {
        switch self {
        case .open(let message): "dlopen: \(message)"
        case .missing(let name): "no \(name)"
        case .result(let call, let code): "\(call) returned \(code)"
        case .noMemoryType: "no host-visible, coherent memory type"
        }
    }

    static func check(_ result: VkResult, _ call: String) throws {
        guard result == VK_SUCCESS else { throw VulkanFailure.result(call, result.rawValue) }
    }
}

// Keeps what a structure points to alive until the call that reads it returns.
final class VulkanArena {
    private var blocks: [UnsafeMutableRawPointer] = []

    deinit {
        for block in blocks { block.deallocate() }
    }

    func value<T>(_ value: T) -> UnsafePointer<T> {
        values([value])
    }

    func values<T>(_ values: [T]) -> UnsafePointer<T> {
        UnsafePointer(storage(values))
    }

    func output<T>(_ value: T) -> UnsafeMutablePointer<T> {
        storage([value])
    }

    func string(_ text: String) -> UnsafePointer<CChar> {
        values(Array(text.utf8CString))
    }

    private func storage<T>(_ values: [T]) -> UnsafeMutablePointer<T> {
        let block = UnsafeMutablePointer<T>.allocate(capacity: max(values.count, 1))
        block.initialize(from: values, count: values.count)
        blocks.append(UnsafeMutableRawPointer(block))
        return block
    }
}
