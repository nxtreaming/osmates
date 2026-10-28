import Foundation
import Testing

@testable import OSMatesAudio

@Suite struct InputConverterTests {
    // A Mac input at another rate, mono Float32, reaches the guest at 48 kHz 16-bit.
    @Test(arguments: [44_100.0, 24_000.0, 48_000.0]) func convertsToFortyEightKilohertz(rate: Double) throws {
        let converter = try #require(InputConverter(from: rate))
        let seconds = 1.0
        let total = Int(rate * seconds)
        let source = (0..<total).map { Float(0.5 * sin(2 * Double.pi * 1000 * Double($0) / rate)) }
        var position = 0
        var output: [Int16] = []
        var perTenMilliseconds: [Int] = []
        // Each 10 ms the device delivers, the guest takes what converted.
        let step = Int(rate / 100)
        while position + step <= total {
            var delivered = Array(source[position..<position + step])
            position += step
            var offered = 0
            var frames = [Int16](repeating: 0, count: 960)
            let count = frames.withUnsafeMutableBufferPointer { frames in
                converter.convert(into: frames) { capacity, samples in
                    let count = min(capacity, delivered.count - offered)
                    for index in 0..<count { samples[index] = delivered[offered + index] }
                    offered += count
                    return count
                }
            }
            delivered.removeAll()
            perTenMilliseconds.append(count)
            output += frames.prefix(count)
        }
        // After the converter's start, 480 frames for each 10 ms, give or take one.
        #expect(perTenMilliseconds.dropFirst(2).allSatisfy { abs($0 - 480) <= 1 })
        // A 1 kHz tone stays 1 kHz: 2 zero crossings a millisecond.
        let settled = Array(output.dropFirst(480))
        let crossings = zip(settled, settled.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count
        let expected = Double(settled.count) / 48
        #expect(abs(Double(crossings) - expected * 2) <= 4)
    }
}

@Suite struct OutputWriteTests {
    // Every 16-bit value has its Float32, 1/32768 a step, so the Mac plays the guest's samples as they are.
    @Test func convertsSixteenBitExactly() {
        let samples: [Int16] = [0, 1, -1, 16384, -16384, .max, .min]
        var floats = [Float](repeating: 0, count: samples.count)
        samples.withUnsafeBufferPointer { samples in
            floats.withUnsafeMutableBufferPointer { CoreAudioOutput.convert(samples, into: $0) }
        }
        #expect(floats == samples.map { Float($0) / 32768 })
        #expect(floats.map { Int16(($0 * 32768).rounded()) } == samples)
    }
}
