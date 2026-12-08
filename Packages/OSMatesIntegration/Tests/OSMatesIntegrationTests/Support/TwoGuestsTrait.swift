import Testing

// One guest at a time (ADR-0055 point 11); OSMATES_TWO_GUESTS=1 runs the tests that need two.
extension IntegrationEnvironment {
    static let allowsTwoGuests = setting("OSMATES_TWO_GUESTS") == "1"
}

extension Trait where Self == ConditionTrait {
    static func requiresTwoGuests(_ reason: String) -> Self {
        let skip = "\(reason), so it runs two guests at once: set OSMATES_TWO_GUESTS=1 on a Mac with room for both."
        return .enabled(if: IntegrationEnvironment.allowsTwoGuests, Comment(rawValue: skip))
    }
}
