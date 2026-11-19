import Foundation

// The tones the sound tests play and record, and what they measure of them (ADR-0099). Samples are 16-bit at 48 kHz.
enum SoundSignal {
    static let rate = 48_000.0

    // A sinusoid at `peak` dBFS, `channels` interleaved.
    static func tone(frequency: Double, peak: Double, seconds: Double, channels: Int = 1) -> [Int16] {
        tone(frequency: frequency, amplitude: 32768 * pow(10, peak / 20), seconds: seconds, channels: channels)
    }

    // A cosine, so that its first frame is loud and `sounding` counts every frame.
    static func tone(frequency: Double, amplitude: Double, seconds: Double, channels: Int = 1) -> [Int16] {
        (0..<Int(seconds * rate)).flatMap { index in
            let sample = Int16(clamping: Int((amplitude * cos(2 * .pi * frequency * Double(index) / rate)).rounded()))
            return Array(repeating: sample, count: channels)
        }
    }

    static func raw(_ samples: [Int16]) -> Data {
        samples.withUnsafeBytes { Data($0) }
    }

    // A RIFF WAVE file of 16-bit PCM.
    static func wave(_ samples: [Int16], channels: Int) -> Data {
        func le<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        let data = raw(samples)
        var file = Data("RIFF".utf8)
        file += le(UInt32(36 + data.count))
        file += Data("WAVEfmt ".utf8)
        file += le(UInt32(16))
        file += le(UInt16(1))
        file += le(UInt16(channels))
        file += le(UInt32(rate))
        file += le(UInt32(Int(rate) * channels * 2))
        file += le(UInt16(channels * 2))
        file += le(UInt16(16))
        file += Data("data".utf8)
        file += le(UInt32(data.count))
        return file + data
    }

    static func samples(_ data: Data) -> [Int16] {
        data.withUnsafeBytes { raw in
            (0..<raw.count / 2).map { Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) }
        }
    }

    // A WAVE file's samples, after its `data` chunk's header.
    static func waveSamples(_ data: Data) -> [Int16] {
        guard let range = data.range(of: Data("data".utf8)), range.upperBound + 4 <= data.count else { return [] }
        return samples(data.subdata(in: range.upperBound + 4..<data.count))
    }

    static func channel(_ samples: [Int16], _ index: Int, of channels: Int) -> [Int16] {
        stride(from: index, to: samples.count, by: channels).map { samples[$0] }
    }

    // From the first to the last sample louder than `threshold`.
    static func sounding(_ samples: [Int16], above threshold: Int16 = 2) -> [Int16] {
        guard let first = samples.firstIndex(where: { abs(Int($0)) > Int(threshold) }),
            let last = samples.lastIndex(where: { abs(Int($0)) > Int(threshold) })
        else { return [] }
        return Array(samples[first...last])
    }

    // The frames a played tone took: from the last zero before its first sample louder than `threshold` to its last
    // louder one. Windows starts a sound on a ramp whose first frame is 0 (0, 4, 8, 12 for a -6 dBFS tone), which
    // `sounding` leaves out.
    static func playedFrames(_ samples: [Int16], above threshold: Int16 = 2) -> Int {
        guard let first = samples.firstIndex(where: { abs(Int($0)) > Int(threshold) }),
            let last = samples.lastIndex(where: { abs(Int($0)) > Int(threshold) })
        else { return 0 }
        return last - (samples[..<first].lastIndex(of: 0) ?? first) + 1
    }

    // The frequency by the zero crossings' interpolated times.
    static func frequency(of samples: [Int16]) -> Double {
        var crossings: [Double] = []
        for index in 1..<max(samples.count, 1) where samples[index - 1] < 0 && samples[index] >= 0 {
            let (before, after) = (Double(samples[index - 1]), Double(samples[index]))
            crossings.append(Double(index - 1) + -before / (after - before))
        }
        guard let first = crossings.first, let last = crossings.last, crossings.count > 1 else { return 0 }
        return Double(crossings.count - 1) * rate / (last - first)
    }

    // The part of the energy at `frequency`, by Goertzel, from 0 to 1.
    static func share(of frequency: Double, in samples: [Int16]) -> Double {
        let coefficient = 2 * cos(2 * .pi * frequency / rate)
        var (previous, beforePrevious) = (0.0, 0.0)
        var total = 0.0
        for sample in samples {
            let value = Double(sample)
            total += value * value
            let current = value + coefficient * previous - beforePrevious
            beforePrevious = previous
            previous = current
        }
        let power = previous * previous + beforePrevious * beforePrevious - coefficient * previous * beforePrevious
        return total == 0 ? 0 : 2 * power / (Double(samples.count) * total)
    }

    static func peak(_ samples: [Int16]) -> Double {
        let loudest = samples.map { abs(Int($0)) }.max() ?? 0
        return loudest == 0 ? -.infinity : 20 * log10(Double(loudest) / 32768)
    }

    // What locates samples that should not be there: how many are not zero, the most common gaps between them and
    // their most common values, then the loudest sample's place, also within a 1 ms packet of 48 frames, and the RMS.
    static func summary(_ samples: [Int16]) -> String {
        func common<T: Hashable & Comparable>(_ values: [T]) -> String {
            Dictionary(values.map { ($0, 1) }, uniquingKeysWith: +).sorted { ($1.value, $0.key) < ($0.value, $1.key) }
                .prefix(5).map { "\($0.key) x\($0.value)" }.joined(separator: ", ")
        }
        let nonzero = samples.indices.filter { samples[$0] != 0 }
        var words = ["\(samples.count) samples, \(nonzero.count) not zero"]
        if !nonzero.isEmpty {
            let gaps = zip(nonzero.dropFirst(), nonzero).map { $0 - $1 }
            words.append("the first at \(nonzero.prefix(8).map(String.init).joined(separator: " "))")
            words.append("gaps \(common(gaps))")
            words.append("values \(common(nonzero.map { samples[$0] }))")
        }
        if let loudest = samples.indices.max(by: { abs(Int(samples[$0])) < abs(Int(samples[$1])) }) {
            words.append(
                "the loudest \(samples[loudest]) at \(loudest) (\(loudest % 48) of 48), peak \(peak(samples)) dBFS, "
                    + "RMS \(rms(samples)) dBFS")
        }
        return words.joined(separator: "; ")
    }

    static func rms(_ samples: [Int16]) -> Double {
        guard !samples.isEmpty else { return -.infinity }
        let mean = samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count)
        return mean == 0 ? -.infinity : 10 * log10(mean) - 20 * log10(32768)
    }
}
