import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0144: the macOS machine's sound device, its output on the Mac's default output, mute and microphone from the
// next start, and silence without the Mac's input. The guest plays at a twentieth of its volume, and the steps with the
// Mac's microphone run only where macOS already allows the worker: nothing is asked.
extension IntegrationTests.MacOS {
    // AVAudioRecorder through JXA, whose bridge has neither AVCaptureDevice nor AVAudioApplication by name (probe 2).
    static let captureScript = """
        ObjC.import('AVFoundation');
        ObjC.import('Foundation');
        function run(argv) {
          var settings = $.NSMutableDictionary.alloc.init;
          settings.setObjectForKey($.NSNumber.numberWithUnsignedInt(1819304813), 'AVFormatIDKey');
          settings.setObjectForKey($.NSNumber.numberWithDouble(48000), 'AVSampleRateKey');
          settings.setObjectForKey($.NSNumber.numberWithInt(1), 'AVNumberOfChannelsKey');
          settings.setObjectForKey($.NSNumber.numberWithInt(16), 'AVLinearPCMBitDepthKey');
          settings.setObjectForKey($.NSNumber.numberWithBool(false), 'AVLinearPCMIsFloatKey');
          settings.setObjectForKey($.NSNumber.numberWithBool(false), 'AVLinearPCMIsBigEndianKey');
          var url = $.NSURL.fileURLWithPath(argv[0]);
          var recorder = $.AVAudioRecorder.alloc.initWithURLSettingsError(url, settings, null);
          if (recorder.isNil()) return 'no recorder';
          recorder.recordForDuration(parseFloat(argv[1]));
          $.NSRunLoop.currentRunLoop.runUntilDate($.NSDate.dateWithTimeIntervalSinceNow(parseFloat(argv[1]) + 1));
          recorder.stop;
          var app = $.NSClassFromString('AVAudioApplication');
          return 'recordPermission ' + app.sharedInstance.recordPermission;
        }
        """
    static let quietPlay = "afplay -v 0.05 /System/Library/Sounds/Submarine.aiff"

    func checksSound(of machine: MachineConfiguration, in environment: IntegrationEnvironment) async throws {
        let name = machine.name
        let started = Date.now
        func sound() throws -> SoundStatus { try #require(try environment.info(of: name).sound, "sound in vm info") }
        func restart() async throws {
            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    try environment.info(of: name).status.state == .stopped
                }, "the stop")
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        }
        func plays() async throws -> Bool {
            _ = try environment.detach(name, ["/bin/sh", "-c", Self.quietPlay])
            return try await environment.eventually(timeout: .seconds(5), every: .milliseconds(250)) {
                AudioProcesses.frameworkPlays()
            }
        }
        let script = environment.workDirectory.appending(path: "\(name)-capture.js")
        try Data(Self.captureScript.utf8).write(to: script)
        defer { try? FileManager.default.removeItem(at: script) }
        try environment.run(environment.cli, "vm", "copy", script.path, "\(name):/var/tmp/osmates-capture.js")
        // The guest's 3 s capture as root, which the guest's own permission gives zeros, and whether the Mac's input ran.
        func capture() async throws -> (samples: [Int16], macRecorded: Bool) {
            let path = "/var/tmp/osmates-capture-\(UUID().uuidString.prefix(6)).wav"
            let job = try environment.detach(
                name, ["osascript", "-l", "JavaScript", "/var/tmp/osmates-capture.js", path, "3"])
            var macRecorded = false
            _ = try await environment.eventually(timeout: .seconds(4), every: .milliseconds(250)) {
                macRecorded = macRecorded || AudioProcesses.frameworkRecords()
                return false
            }
            print("macOS sound: the capture \(job) ran; the framework's service recorded the Mac: \(macRecorded).")
            let local = environment.workDirectory.appending(path: "\(name)-\(UUID().uuidString.prefix(6)).wav")
            defer { try? FileManager.default.removeItem(at: local) }
            #expect(
                try await environment.eventually(timeout: .seconds(20)) {
                    (try? environment.run(environment.cli, "vm", "copy", "\(name):\(path)", local.path)) != nil
                }, "the guest's recording")
            let samples = SoundSignal.waveSamples((try? Data(contentsOf: local)) ?? Data())
            print("macOS sound: \(SoundSignal.summary(samples))")
            return (samples, macRecorded)
        }

        // (0) The new device leaves the virtio Ethernet at en0, which reaches the guest's gateway (probe 1).
        let ports = try environment.guestOutput(name, "networksetup", "-listallhardwareports")
        #expect(ports.contains("Device: en0"), "\(ports)")
        let route = try environment.guestOutput(name, "route", "-n", "get", "default")
        let gateway = try #require(
            route.firstMatch(of: /gateway: ([0-9.]+)/).map { String($0.output.1) }, "the default route: \(route)")
        #expect(route.contains("interface: en0"), "\(route)")
        #expect(try environment.exec(name, ["ping", "-c", "1", "-t", "5", gateway]).exitCode == 0, "ping \(gateway)")

        // (1) One Apple Virtual Sound Device with both directions (probe 1).
        let devices = try environment.guestOutput(name, "system_profiler", "SPAudioDataType")
        #expect(devices.contains("Output Channels") && devices.contains("Input Channels"), "\(devices)")
        _ = try environment.guestOutput(name, "osascript", "-e", "set volume output volume 5")

        // (2) Unmuted from its start, the framework's service plays on the Mac's default output.
        if try sound().settings.muted || sound().thisRun?.plays != true {
            try environment.run(environment.cli, "vm", "set", name, "--no-mute")
            try await restart()
            _ = try environment.guestOutput(name, "osascript", "-e", "set volume output volume 5")
        }
        // The worker reports the run it built, and a run that does not record is built without a source.
        #expect(try sound().thisRun == FrameworkSound(plays: true, records: false, source: false))
        #expect(try await plays(), "the Mac's default output within 5 s: \(AudioProcesses.framework())")

        // (3) Muted while it runs: this run still plays, the next start does not.
        try environment.run(environment.cli, "vm", "set", name, "--mute")
        let muted = try sound()
        #expect(muted.settings.muted && muted.thisRun?.plays == true, "\(muted)")
        #expect(try await plays(), "this run plays until it stops")
        try await restart()
        _ = try environment.detach(name, ["/bin/sh", "-c", Self.quietPlay])
        #expect(
            try await !environment.eventually(timeout: .seconds(5), every: .milliseconds(250)) {
                AudioProcesses.frameworkPlays(onDefaultOutput: false)
            }, "a muted run plays nothing on the Mac")

        // (4) Microphone off: the guest records 3 s of zeros, the Mac's input never runs and nothing asks for it.
        #expect(try sound().microphone == .off)
        let silent = try await capture()
        #expect(silent.samples.count >= 120_000, "at least 2.5 s of frames: \(silent.samples.count)")
        #expect(silent.samples.allSatisfy { $0 == 0 })
        #expect(!silent.macRecorded, "the framework's service ran no input")
        let log = try IntegrationEnvironment.run(
            URL(filePath: "/usr/bin/log"), PrivacyLog.showArguments(since: started))
        #expect(
            PrivacyLog.requests(
                in: log, by: PrivacyLog.osmatesdWorkersAndFramework, for: ["kTCCServiceMicrophone"],
                preflights: false
            ).isEmpty, "no request for the microphone since \(started)")

        // (5) Only where macOS already allows the worker and the Mac has an input; nothing is asked otherwise. Without
        // an input no run gets a source whatever osmatesd decided, so (4) proves the silence on neither side.
        let hasInput = IntegrationTests.CoreAudioSound.hasInput
        if try sound().access == .granted, hasInput {
            try await recordsUnderTheRules(name, sound: sound, restart: restart, capture: capture, in: environment)
        } else if hasInput {
            print(
                "macOS sound: step 5 skipped: macOS has not allowed the worker the microphone. Only the Mac's side "
                    + "proved the silence: no input ran and nothing asked.")
        } else {
            print(
                "macOS sound: step 5 skipped: the Mac has no input. Neither side proved the source is left out on this "
                    + "Mac; VirtualMachineSoundDeviceTests and FrameworkSoundStateTests do.")
        }

        // (6) An agent's clone is muted with its microphone off; it never starts.
        try environment.allowAgentsToMakeMachines()
        let session = try MCPSession(environment: environment, machine: name)
        let clone = "\(name)-agent"
        let cloned = try session.call("vm_clone", ["source": name, "name": clone])
        session.close()
        #expect(cloned["isError"] == nil, "\(MCPSession.text(of: cloned))")
        defer { environment.remove(clone) }
        #expect(try environment.info(of: clone).sound?.settings == .quiet)

        // (7) Unmuted and playing, a suspend and a resume keep the run's sound.
        try environment.run(environment.cli, "vm", "set", name, "--no-mute")
        try await restart()
        _ = try environment.guestOutput(name, "osascript", "-e", "set volume output volume 5")
        _ = try environment.detach(name, ["/bin/sh", "-c", "for i in $(seq 30); do \(Self.quietPlay); done"])
        #expect(try await environment.eventually(timeout: .seconds(5)) { AudioProcesses.frameworkPlays() })
        try environment.run(environment.cli, "vm", "suspend", name)
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        #expect(
            try await environment.eventually(timeout: .seconds(5), every: .milliseconds(250)) {
                AudioProcesses.frameworkPlays()
            }, "output again within 5 s of the resume")
        #expect(try environment.exec(name, ["pgrep", "afplay"]).exitCode == 0, "afplay runs on")
        _ = try environment.exec(name, ["pkill", "-f", "afplay"])
        try environment.run(environment.cli, "vm", "set", name, "--mute")
    }

    // Microphone on from the next start: connected, no agent's lease while it records, and a run started under a lease
    // records silence.
    private func recordsUnderTheRules(
        _ name: String, sound: () throws -> SoundStatus, restart: () async throws -> Void,
        capture: () async throws -> (samples: [Int16], macRecorded: Bool), in environment: IntegrationEnvironment
    ) async throws {
        try environment.run(environment.cli, "vm", "set", name, "--microphone")
        try await restart()
        #expect(try sound().microphone == .connected)
        let heard = try await capture()
        #expect(heard.macRecorded, "the framework's service ran the Mac's input")
        // The capture runs as root, whose microphone the guest denies (probe 2): that the guest hears the Mac is the
        // owner's check of a capture in the account's session (train F7).
        if heard.samples.allSatisfy({ $0 == 0 }) {
            print("macOS sound: the guest gave root's capture zeros; a capture with sound is the owner's check.")
        }
        let session = try MCPSession(environment: environment, machine: name)
        defer { session.close() }
        let before = try environment.run(environment.cli, "snapshot", "list", name)
        let refused = try session.call("control_acquire", ["vm": name])
        #expect(MCPSession.text(of: refused).contains("records from the Mac's microphone"), "\(refused)")
        #expect(try environment.run(environment.cli, "snapshot", "list", name) == before, "no session snapshot")

        try environment.run(environment.cli, "vm", "stop", name)
        #expect(
            try await environment.eventually(timeout: .seconds(120)) {
                try environment.info(of: name).status.state == .stopped
            })
        let taken = try session.call("control_acquire", ["vm": name])
        #expect(taken["isError"] == nil, "\(MCPSession.text(of: taken))")
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        let held = try sound()
        #expect(held.thisRun?.records == false && held.microphone == .heldForAgent, "\(held)")
        let silent = try await capture()
        #expect(!silent.macRecorded && silent.samples.allSatisfy { $0 == 0 })
        _ = try session.call("control_release", ["vm": name])
        #expect(try sound().microphone == .nextStart)
        try environment.run(environment.cli, "vm", "set", name, "--no-microphone")
    }
}
