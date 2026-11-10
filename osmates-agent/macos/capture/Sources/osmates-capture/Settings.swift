import CaptureCore

// What the session helper passes: the interval and the encode cap of the worker's `capture/open`, and the credits
// and newest full request the agent read while it held the connection.
struct Settings: Sendable {
    let interval: Duration
    let maximumPixels: Int
    let credits: Int
    let newestFull: UInt64

    init?(_ arguments: [String]) {
        guard arguments.count == 4, let interval = Int(arguments[0]), (16...1000).contains(interval),
            let maximumPixels = Int(arguments[1]), (4096...Wire.maximumPixels).contains(maximumPixels),
            let credits = Int(arguments[2]), (0...Wire.maximumCredits).contains(credits),
            let newestFull = UInt64(arguments[3])
        else { return nil }
        self.interval = .milliseconds(interval)
        self.maximumPixels = maximumPixels
        self.credits = credits
        self.newestFull = newestFull
    }

    static let usage = "usage: osmates-capture <interval ms> <max pixels> <credits> <newest full>"
}
