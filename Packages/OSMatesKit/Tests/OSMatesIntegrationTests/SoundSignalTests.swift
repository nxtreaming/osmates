import Testing

struct SoundSignalTests {
    @Test func thePlaybackToneKeepsAllFrames() {
        let tone = SoundSignal.tone(frequency: 1000, peak: -6, seconds: 3, channels: 2)
        #expect(tone.count == 288_000)
        let decoded = SoundSignal.waveSamples(SoundSignal.wave(tone, channels: 2))
        #expect(decoded == tone)
        for channel in 0..<2 {
            let samples = SoundSignal.channel(decoded, channel, of: 2)
            #expect(samples.count == 144_000)
            #expect(SoundSignal.sounding(samples).count == 144_000)
        }
    }
}
