import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// A Linux desktop plays and records from its first start, with nothing set up by hand (ADR-0144 point 10). The sound
// devices leave the network device in slot 1, the guest's sound server takes the output card and the input card, a
// quiet tone through the first runs the Mac's output and comes back through the sink's monitor, and with the
// microphone off the input card records silence while the Mac's input never runs and nothing asks for it.
extension IntegrationTests.LinuxDesktop {
    // Run as the account at the screen; each writes its file, then a marker the test waits for.
    static func playAndRecordBack(_ id: String) -> String {
        """
        pactl set-sink-volume @DEFAULT_SINK@ 100%
        parec -d @DEFAULT_MONITOR@ --raw --format=s16le --rate=48000 --channels=1 > /var/tmp/osmates-back-\(id).raw &
        recorder=$!
        sleep 1
        paplay /var/tmp/osmates-tone-\(id).wav
        sleep 1
        kill $recorder
        wait $recorder
        touch /var/tmp/osmates-back-\(id).done
        """
    }

    static func recordThreeSeconds(_ id: String) -> String {
        """
        parec -d @DEFAULT_SOURCE@ --raw --format=s16le --rate=48000 --channels=1 > /var/tmp/osmates-mic-\(id).raw &
        recorder=$!
        sleep 3
        kill $recorder
        wait $recorder
        touch /var/tmp/osmates-mic-\(id).done
        """
    }

    func checkSound(of name: String, in environment: IntegrationEnvironment) async throws {
        let started = Date.now
        let id = UUID().uuidString.prefix(6).lowercased()

        // (0) The network device keeps slot 1, so its name, which the default route uses.
        let interfaces = try guest(name, "ls /sys/class/net", in: environment)
        #expect(interfaces.split(separator: "\n").contains("enp0s1"), "\(interfaces)")
        let nic = try guest(name, "readlink -f /sys/class/net/enp0s1/device", in: environment)
        #expect(nic.contains("/0000:00:01.0/"), "\(nic)")
        let route = try guest(name, "ip route show default", in: environment)
        #expect(route.contains("dev enp0s1"), "\(route)")

        // (1) virtio_snd took both devices, one card with a playback PCM device and one with a capture PCM device, and the
        // sound server lists the cards by their PCI addresses.
        let devices = try guest(name, Self.soundDevices, in: environment)
        func device(_ direction: String) throws -> String {
            let line = devices.split(separator: "\n").first { $0.hasPrefix("\(direction) ") } ?? ""
            return try #require(
                line.firstMatch(of: /0000:00:[0-9a-f]{2}\.[0-7]/).map { String($0.output) },
                "virtio_snd \(direction): \(devices)")
        }
        let address = try device("p")
        let input = try device("c")
        #expect(address != input, "an output card and an input card: \(devices)")
        print("Linux desktop sound: \(name) virtio_snd output at \(address), input at \(input), network at \(nic)")
        print("Linux desktop sound: \(try guest(name, "cat /proc/asound/cards", in: environment))")
        let card = "alsa_card.pci-" + address.replacing(":", with: "_")
        var cards = ""
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                cards = (try? desktop(name, "pactl list cards short", in: environment)) ?? cards
                return cards.contains(card)
            }, "\(card) in pactl's cards: \(cards)")
        print("Linux desktop sound: \(try desktop(name, "pactl info | grep -i '^server name'", in: environment))")
        let sinks = "pactl get-default-sink; pactl list sinks short; cat /proc/asound/cards"
        print("Linux desktop sound: default sink and sinks: \((try? desktop(name, sinks, in: environment)) ?? "none")")
        // The card's PCM devices and the server's profiles for them: a card whose analog profile does not open its
        // playback device has no output sink, and the default sink is then auto_null.
        let layout = "cat /proc/asound/pcm; aplay -l; arecord -l; pactl list cards; pactl list sources short"
        Attachment.record(
            (try? desktop(name, layout + " 2>&1", in: environment)) ?? "the listing did not run",
            named: "\(name)-sound-cards.txt")
        let cardSink = "alsa_output.pci-" + address.replacing(":", with: "_")
        var defaultSink = ""
        let onTheCard = try await environment.eventually(timeout: .seconds(10)) {
            defaultSink = (try? desktop(name, "pactl get-default-sink", in: environment)) ?? defaultSink
            return defaultSink.hasPrefix(cardSink)
        }
        #expect(onTheCard, "the default sink is \(defaultSink), not \(cardSink)*")
        let cardSource = "alsa_input.pci-" + input.replacing(":", with: "_")
        var defaultSource = ""
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                defaultSource = (try? desktop(name, "pactl get-default-source", in: environment)) ?? defaultSource
                return defaultSource.hasPrefix(cardSource)
            }, "the default source is \(defaultSource), not \(cardSource)*")

        // A person's machine plays from its creation, with the microphone off.
        let sound = try #require(try environment.info(of: name).sound, "sound in vm info")
        #expect(sound.settings == .standard && sound.microphone == .off, "\(sound)")
        #expect(sound.thisRun == FrameworkSound(plays: true, records: false, source: false), "\(sound)")

        // (2) A 1 kHz tone at -40 dBFS through the default sink runs the Mac's default output, and its monitor gives
        // the tone back at its frequency and level.
        let tone = environment.workDirectory.appending(path: "\(name)-tone.wav")
        try SoundSignal.wave(SoundSignal.tone(frequency: 1000, peak: -40, seconds: 3, channels: 2), channels: 2)
            .write(to: tone)
        defer { try? FileManager.default.removeItem(at: tone) }
        try environment.run(environment.cli, "vm", "copy", tone.path, "\(name):/var/tmp/osmates-tone-\(id).wav")
        _ = try guest(name, "chmod 0644 /var/tmp/osmates-tone-\(id).wav", in: environment)
        _ = try environment.detach(name, ["sh", "-c", Self.playAndRecordBack(id)], options: ["--desktop"])
        let played = try await environment.eventually(timeout: .seconds(6), every: .milliseconds(250)) {
            AudioProcesses.frameworkPlays()
        }
        #expect(played, "the Mac's default output within 5 s of the tone: \(AudioProcesses.framework())")
        let back = try await fetch("/var/tmp/osmates-back-\(id)", of: name, in: environment)
        if !played || !onTheCard {
            try await keepEachPlaybackDevice(of: name, playing: "/var/tmp/osmates-tone-\(id).wav", in: environment)
        }
        let heard = SoundSignal.sounding(back)
        print("Linux desktop sound: the tone back: \(SoundSignal.summary(heard))")
        #expect(heard.count >= 2 * 48_000, "at least 2 s of the tone: \(heard.count) frames")
        #expect(abs(SoundSignal.frequency(of: heard) - 1000) <= 1, "\(SoundSignal.frequency(of: heard)) Hz")
        #expect(abs(SoundSignal.peak(heard) + 40) <= 1, "\(SoundSignal.peak(heard)) dBFS")

        // (3) Microphone off: 3 s of zeros from the card, no input on the Mac and no request for it.
        _ = try environment.detach(name, ["sh", "-c", Self.recordThreeSeconds(id)], options: ["--desktop"])
        var macRecorded = false
        _ = try await environment.eventually(timeout: .seconds(4), every: .milliseconds(250)) {
            macRecorded = macRecorded || AudioProcesses.frameworkRecords()
            return false
        }
        let silence = try await fetch("/var/tmp/osmates-mic-\(id)", of: name, in: environment)
        print("Linux desktop sound: the microphone: \(SoundSignal.summary(silence))")
        #expect(silence.count >= 120_000, "at least 2.5 s of frames: \(silence.count)")
        #expect(silence.allSatisfy { $0 == 0 })
        #expect(!macRecorded, "the framework's service ran no input")
        let log = try IntegrationEnvironment.run(
            URL(filePath: "/usr/bin/log"), PrivacyLog.showArguments(since: started))
        #expect(
            PrivacyLog.requests(
                in: log, by: PrivacyLog.osmatesdWorkersAndFramework, for: ["kTCCServiceMicrophone"],
                preflights: false
            ).isEmpty, "no request for the microphone since \(started)")
        _ = try guest(name, "rm -f /var/tmp/osmates-*-\(id).*", in: environment)
    }

    // Each virtio_snd device's PCI path and the direction of each PCM device of its card: p or c.
    static let soundDevices = #"""
        for d in /sys/bus/virtio/drivers/virtio_snd/virtio*; do
          p=$(readlink -f "$d")
          for pcm in "$p"/sound/card*/pcmC*; do
            [ -e "$pcm" ] && echo "${pcm##*[0-9]} $p"
          done
        done
        """#

    // The tone straight to each playback device of every card, past the sound server, with the device's hw_params
    // while it plays and whether the Mac's output ran.
    private func keepEachPlaybackDevice(of name: String, playing tone: String, in environment: IntegrationEnvironment)
        async throws
    {
        let pcm = (try? guest(name, "cat /proc/asound/pcm", in: environment)) ?? ""
        let devices = pcm.split(separator: "\n").filter { $0.contains("playback") }.compactMap { line in
            line.firstMatch(of: /^(\d+)-(\d+):/).flatMap { match in
                Int(match.output.1).flatMap { card in Int(match.output.2).map { (card, $0) } }
            }
        }
        var kept = ["/proc/asound/pcm:\n\(pcm)", "playback devices: \(devices.map { "hw:\($0),\($1)" })"]
        for (card, device) in devices {
            let script = """
                aplay -D hw:\(card),\(device) \(tone) > /var/tmp/osmates-aplay.txt 2>&1 &
                player=$!
                sleep 1
                cat /proc/asound/card\(card)/pcm\(device)p/sub0/hw_params
                wait $player
                echo "aplay exit $?"
                cat /var/tmp/osmates-aplay.txt
                """
            let job = try environment.detach(name, ["sh", "-c", script], options: ["--desktop"])
            let ran = try await environment.eventually(timeout: .seconds(3), every: .milliseconds(250)) {
                AudioProcesses.frameworkPlays()
            }
            _ = try? environment.run(environment.cli, "job", "status", job, "--wait", "--json", timeout: .seconds(30))
            let output = try? environment.run(environment.cli, "job", "output", job)
            kept.append("hw:\(card),\(device): the Mac's output ran \(ran)\n\(output ?? "no job output")")
        }
        Attachment.record(kept.joined(separator: "\n\n"), named: "\(name)-aplay-hw.txt")
    }

    // A recording the account made, once its marker shows.
    private func fetch(_ stem: String, of name: String, in environment: IntegrationEnvironment) async throws -> [Int16]
    {
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                (try? guest(name, "test -e \(stem).done && echo done", in: environment)) == "done"
            }, "\(stem).done")
        let local = environment.workDirectory.appending(path: "\(name)-\(UUID().uuidString.prefix(6)).raw")
        defer { try? FileManager.default.removeItem(at: local) }
        try environment.run(environment.cli, "vm", "copy", "\(name):\(stem).raw", local.path)
        return SoundSignal.samples(try Data(contentsOf: local))
    }
}
