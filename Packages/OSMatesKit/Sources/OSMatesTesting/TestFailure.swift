public struct TestFailure: Error, CustomStringConvertible {
    public var description: String

    public init(description: String = "simulated failure") {
        self.description = description
    }
}
