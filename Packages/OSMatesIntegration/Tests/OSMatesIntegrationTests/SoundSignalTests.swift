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

    // Windows' start ramp makes the tone's first frame 0: counted from the zero before it, every frame is there, and
    // a frame lost inside the tone still shows.
    @Test func countsAPlayedToneFromTheZeroBeforeItsRamp() {
        let tone = SoundSignal.tone(frequency: 1000, peak: -6, seconds: 3)
        let ramped = tone.enumerated().map { index, sample in index < 4 ? Int16(index * 4) : sample }
        let played = Array(repeating: Int16(0), count: 64) + ramped + Array(repeating: 0, count: 100)
        #expect(SoundSignal.sounding(played).count == 143_999)
        #expect(SoundSignal.playedFrames(played) == 144_000)
        var lost = played
        lost.remove(at: 64 + 72_000)
        #expect(SoundSignal.playedFrames(lost) == 143_999)
        #expect(SoundSignal.playedFrames(Array(repeating: 0, count: 10)) == 0)
    }
}
