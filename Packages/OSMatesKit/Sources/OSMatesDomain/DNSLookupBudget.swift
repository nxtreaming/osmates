public enum DNSLookupBudget {
    public static let upstreamWait: Duration = .seconds(1)
    public static let resolverWait: Duration = .seconds(4)
    public static let tickInterval: Duration = .milliseconds(250)
    public static let lookupTimeout: Duration = .seconds(6)
}
