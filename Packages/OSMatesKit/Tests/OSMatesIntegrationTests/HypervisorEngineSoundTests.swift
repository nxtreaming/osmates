import Foundation
import OSMatesDomain
import Testing

// ADR-0099: Ubuntu's snd-usb-audio plays and records through OSMates Audio, with a Debug worker's TestSound files in
// place of the Mac's devices, so the tones are exact and nothing sounds in the room.
extension IntegrationTests.HypervisorEngine {
    static let testSound = (domain: "com.osmates.OSMates.Worker", key: "TestSound")

    @Test(.timeLimit(.minutes(15)))
    func playsAndRecordsThroughUSBAudio() async throws {
        let environment = try #require(environment)
        let packages = try #require(IntegrationEnvironment.alsaPackages, "make integration sets OSMATES_ALSA_DEBS")
        let debs = try FileManager.default.contentsOfDirectory(at: packages, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "deb" }
        #expect(debs.count == 7, "\(debs)")
        let folder = environment.workDirectory.appending(
            path: "sound-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let microphone = SoundSignal.tone(frequency: 440, peak: -12, seconds: 3)
        try SoundSignal.raw(microphone).write(to: folder.appending(path: "input.raw"))
        let defaults = URL(filePath: "/usr/bin/defaults")
        // The guest plays 2 s of 1 kHz at -6.02 dBFS, a cosine whose first frame `sounding` counts too, shows its
        // stream, then records 2 s again and again.
        let probe = #"""
            systemctl mask --runtime --now serial-getty@ttyAMA0.service
            say() { printf '%s\n' "$*" > /dev/ttyAMA0; }
            mkdir -p /mnt/seed && mount -o ro LABEL=cidata /mnt/seed
            dpkg -i /mnt/seed/*.deb > /tmp/dpkg.log 2>&1
            say "SOUND dpkg $?"
            say "SOUND modinfo $(modinfo -n snd-usb-audio)"
            card=$(awk '/OSMates Audio/ { print $1; exit }' /proc/asound/cards)
            say "SOUND card $card"
            aplay -l | grep -q 'OSMates Audio' && say "SOUND aplay lists it"
            arecord -l | grep -q 'OSMates Audio' && say "SOUND arecord lists it"
            python3 - <<'PY'
            import math, struct, wave
            with wave.open('/tmp/tone.wav', 'wb') as w:
                w.setnchannels(2); w.setsampwidth(2); w.setframerate(48000)
                w.writeframes(b''.join(struct.pack('<hh', s, s) for s in
                    (round(16384 * math.cos(2 * math.pi * 1000 * i / 48000)) for i in range(96000))))
            PY
            ( sleep 1; cat /proc/asound/card$card/stream0 > /tmp/stream0.txt ) &
            aplay -q -D hw:$card,0 --period-size=480 --buffer-size=1920 /tmp/tone.wav
            say "SOUND played $?"
            wait
            while IFS= read -r line; do say "STREAM $line"; done < /tmp/stream0.txt
            n=0
            while [ $n -lt 30 ]; do
              arecord -q -D hw:$card,0 -f S16_LE -r 48000 -c 1 -d 2 /tmp/rec.wav
              say "RECORDED $n $(python3 - <<'PY'
            import math, wave
            with wave.open('/tmp/rec.wav') as w:
                data = w.readframes(w.getnframes())
            s = [int.from_bytes(data[i:i + 2], 'little', signed=True) for i in range(0, len(data), 2)][4800:]
            peak = max((abs(x) for x in s), default=0)
            ups = [i for i in range(1, len(s)) if s[i - 1] < 0 <= s[i]]
            freq = (len(ups) - 1) * 48000 / (ups[-1] - ups[0]) if len(ups) > 1 else 0
            level = 20 * math.log10(peak / 32768) if peak else -999
            print(f'zeros={int(peak == 0)} freq={freq:.2f} peak={level:.2f}')
            PY
            )"
              n=$((n + 1))
              sleep 1
            done
            say SOUNDPROBE-END
            """#
        // The worker reads the files from the machine's first stream on, and never asks macOS for its microphone.
        let id = VirtualMachineID()
        try environment.run(
            defaults, "write", Self.testSound.domain, Self.testSound.key, "-dict-add", id.description, folder.path)
        defer { _ = try? environment.run(defaults, "delete", Self.testSound.domain, Self.testSound.key) }
        let (spec, files) = try await environment.startEngineLinux(
            named: "uefi-sound", running: probe, network: nil, seedFiles: debs,
            sound: SoundSettings(muted: false, microphone: true), machine: id)
        defer { remove(files + [folder]) }
        defer { environment.stop(spec) }

        func lines() -> [String] {
            Self.text(of: environment.console(of: spec)).split(separator: "\n").map {
                $0.trimmingCharacters(in: .whitespaces)
            }
        }
        #expect(
            try await environment.eventually(timeout: .seconds(300)) {
                lines().contains { $0.hasPrefix("SOUND played") }
            },
            "\(lines().suffix(40))")
        let report = lines()
        #expect(report.contains("SOUND dpkg 0"), "\(report)")
        #expect(report.contains { $0.hasPrefix("SOUND modinfo /lib/modules/") }, "\(report)")
        #expect(report.contains("SOUND aplay lists it") && report.contains("SOUND arecord lists it"), "\(report)")
        #expect(report.contains("SOUND played 0"), "\(report)")
        #expect(report.contains { $0.hasPrefix("STREAM") && $0.contains("Sync Endpoint: 0x81 (1 IN)") }, "\(report)")
        #expect(report.contains { $0.contains("Momentary freq = 48000 Hz (0x6.0000)") }, "\(report)")
        #expect(report.contains { $0.contains("Feedback Format = 13.19") }, "\(report)")

        let played = SoundSignal.samples(try Data(contentsOf: folder.appending(path: "output.raw")))
        let left = SoundSignal.sounding(SoundSignal.channel(played, 0, of: 2))
        #expect(abs(SoundSignal.frequency(of: left) - 1000) <= 1, "\(SoundSignal.frequency(of: left)) Hz")
        #expect(abs(SoundSignal.peak(left) + 6.02) <= 0.1, "\(SoundSignal.peak(left)) dBFS")
        #expect((95_952...96_048).contains(left.count), "\(left.count) frames sounded")

        func recordings() -> [String] { lines().filter { $0.hasPrefix("RECORDED") } }
        #expect(
            try await environment.eventually(timeout: .seconds(120)) { !recordings().isEmpty }, "\(lines().suffix(20))")
        let first = try #require(recordings().first)
        let measured = try #require(first.firstMatch(of: /zeros=0 freq=([0-9.]+) peak=(-?[0-9.]+)/), "\(first)")
        #expect(abs((Double(measured.1) ?? 0) - 440) <= 1, "\(first)")
        #expect(abs((Double(measured.2) ?? 0) + 12) <= 0.5, "\(first)")

        // Counted once the change applies: the recording then under way may hold the tone, every later one is zeros.
        try environment.run(environment.cli, "vm", "set", spec.name, "--no-microphone")
        let before = recordings().count
        #expect(
            try await environment.eventually(timeout: .seconds(60)) { recordings().count >= before + 3 },
            "\(recordings())")
        let off = recordings().dropFirst(before + 1)
        #expect(!off.isEmpty && off.allSatisfy { $0.contains("zeros=1") }, "\(recordings())")
    }
}
