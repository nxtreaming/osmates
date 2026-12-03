// The Mac's internal battery as macOS reports it (ADR-0050).
public struct HostBattery: Hashable, Sendable {
    public var isPresent: Bool
    public var isOnExternalPower: Bool
    public var isCharging: Bool
    // Percent of a full charge, 0 to 100.
    public var charge: Int
    // macOS's estimates; nil while it calculates or when they do not apply.
    public var timeToEmpty: Duration?
    public var timeToFull: Duration?

    public init(
        isPresent: Bool, isOnExternalPower: Bool, isCharging: Bool, charge: Int, timeToEmpty: Duration? = nil,
        timeToFull: Duration? = nil
    ) {
        self.isPresent = isPresent
        self.isOnExternalPower = isOnExternalPower
        self.isCharging = isCharging
        self.charge = charge
        self.timeToEmpty = timeToEmpty
        self.timeToFull = timeToFull
    }
}
