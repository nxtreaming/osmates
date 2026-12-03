import Foundation

extension Duration {
    // As a person reads a wait: whole seconds from a second up, milliseconds below.
    public var spoken: String {
        let shown = self >= .seconds(1) ? Duration.seconds(components.seconds) : max(.zero, self)
        return shown.formatted(
            .units(allowed: [.hours, .minutes, .seconds, .milliseconds], width: .wide, fractionalPart: .hide))
    }
}
