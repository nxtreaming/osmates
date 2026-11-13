import OSMatesApplication

public struct FakeNestedVirtualizationSupport: NestedVirtualizationSupport {
    public var isSupported: Bool

    public init(isSupported: Bool) {
        self.isSupported = isSupported
    }
}
