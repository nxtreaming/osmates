import Foundation

// What one guest may have the renderer hold in the Mac's memory, checked before the renderer allocates it.
public struct GPULimits: Equatable, Sendable {
    // Live resources: Mesa makes one for each buffer and texture a program keeps.
    public var resources: Int
    public var resourceBytes: Int
    // Live contexts, one for each guest process that draws with OpenGL.
    public var contexts: Int
    // Backing entries of all resources together; each holds a mapping of guest memory.
    public var backingEntries: Int
    // Fits an ATTACH_BACKING of `GPUProtocol.largestBacking` entries; Mesa's command buffers stay under 300 KiB.
    public var requestBytes: Int

    public init(resources: Int, resourceBytes: Int, contexts: Int, backingEntries: Int, requestBytes: Int) {
        self.resources = resources
        self.resourceBytes = resourceBytes
        self.contexts = contexts
        self.backingEntries = backingEntries
        self.requestBytes = requestBytes
    }

    // A 2880 by 1800 desktop with a browser holds a few hundred MiB of resources.
    public static let standard = GPULimits(
        resources: 1 << 15, resourceBytes: 2 << 30, contexts: 64, backingEntries: 1 << 20,
        requestBytes: 32 + 16 * GPUProtocol.largestBacking)

    // GL_MAX_TEXTURE_SIZE of ANGLE on Metal.
    static let largestSide: UInt32 = 1 << 14
    static let largestDepth: UInt32 = 2048
    static let largestSamples: UInt32 = 16
    static let largestLevel: UInt32 = 14
    // R64G64B64A64's texel, the largest of virgl's formats.
    static let largestTexel = 32
    static let largestCapset = 1 << 16
}

// What the device did, for the log and the tests.
public struct GPUCounters: Equatable, Sendable {
    public var requests = 0
    // Requests answered with an error.
    public var refused = 0
    public var rendererErrors = 0
    public var lostContexts = 0
    public var fencesCreated = 0
    public var fencesCompleted = 0
    public var pendingFences = 0
    public var resources = 0
    public var resourceBytes = 0
    public var contexts = 0
    public var backingEntries = 0
    public var flushes = 0
    public var resets = 0

    public init() {}
}
