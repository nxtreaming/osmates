#if DEBUG
    import Foundation

    // Input to frame timing for the app window spike (ADR-0202 point 8).
    public struct InputLatency<C: Clock> where C.Duration == Duration {
        public struct Sample: Hashable, Sendable {
            public var trial: String
            public var input: String
            // Nil for a missed input.
            public var latency: Duration?
        }

        public struct Summary: Hashable, Sendable {
            public var trial: String
            public var count: Int
            public var missed: Int
            public var median: Duration?
            public var p95: Duration?
            public var maximum: Duration?
        }

        // A caret's blink is at most 4 pixels wide at 200 %.
        public static var minimumWidth: Int { 9 }

        public let clock: C
        public var limit: Duration
        public private(set) var samples: [Sample] = []
        public private(set) var blinks = 0
        private var pending: (trial: String, input: String, at: C.Instant)?

        public init(clock: C, limit: Duration = .seconds(2)) {
            self.clock = clock
            self.limit = limit
        }

        public var isWaiting: Bool { pending != nil }

        @discardableResult
        public mutating func input(_ input: String, in trial: String) -> C.Instant {
            if let pending {
                samples.append(Sample(trial: pending.trial, input: pending.input, latency: nil))
            }
            let now = clock.now
            pending = (trial, input, now)
            return now
        }

        @discardableResult
        public mutating func shown(changeWidth width: Int?, at shownAt: C.Instant) -> Sample? {
            guard let pending, let width else { return nil }
            guard width >= Self.minimumWidth else {
                blinks += 1
                return nil
            }
            let latency = pending.at.duration(to: shownAt)
            guard latency <= limit else { return expire(at: shownAt) }
            self.pending = nil
            let sample = Sample(trial: pending.trial, input: pending.input, latency: max(latency, .zero))
            samples.append(sample)
            return sample
        }

        @discardableResult
        public mutating func expire(at now: C.Instant? = nil) -> Sample? {
            guard let pending, pending.at.duration(to: now ?? clock.now) > limit else { return nil }
            self.pending = nil
            let sample = Sample(trial: pending.trial, input: pending.input, latency: nil)
            samples.append(sample)
            return sample
        }

        public var summaries: [Summary] {
            var order: [String] = []
            var byTrial: [String: [Sample]] = [:]
            for sample in samples {
                if byTrial[sample.trial] == nil {
                    order.append(sample.trial)
                }
                byTrial[sample.trial, default: []].append(sample)
            }
            return order.map { trial in
                let samples = byTrial[trial] ?? []
                let times = samples.compactMap(\.latency).sorted()
                return Summary(
                    trial: trial, count: times.count, missed: samples.count - times.count,
                    median: Self.percentile(50, of: times), p95: Self.percentile(95, of: times), maximum: times.last)
            }
        }

        // Nearest rank.
        public static func percentile(_ percent: Int, of sorted: [Duration]) -> Duration? {
            guard !sorted.isEmpty else { return nil }
            let rank = Int((Double(percent) / 100 * Double(sorted.count)).rounded(.up))
            return sorted[min(max(rank, 1), sorted.count) - 1]
        }

        public var report: String {
            var lines = ["trial            inputs  missed  median ms  p95 ms  max ms"]
            for summary in summaries {
                lines.append(
                    [
                        summary.trial.padding(toLength: 16, withPad: " ", startingAt: 0),
                        Self.column(String(summary.count), 6), Self.column(String(summary.missed), 7),
                        Self.column(Self.milliseconds(summary.median), 9),
                        Self.column(Self.milliseconds(summary.p95), 6),
                        Self.column(Self.milliseconds(summary.maximum), 6),
                    ].joined(separator: "  "))
            }
            lines.append("changes narrower than \(Self.minimumWidth) px while an input waited: \(blinks)")
            return lines.joined(separator: "\n")
        }

        public static func milliseconds(_ duration: Duration?) -> String {
            guard let duration else { return "-" }
            let (seconds, attoseconds) = duration.components
            return String(format: "%.1f", Double(seconds) * 1000 + Double(attoseconds) / 1e15)
        }

        private static func column(_ text: String, _ width: Int) -> String {
            String(repeating: " ", count: max(0, width - text.count)) + text
        }
    }
#endif
