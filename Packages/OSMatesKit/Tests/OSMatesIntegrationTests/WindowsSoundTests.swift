import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0099: Windows plays and records through OSMates Audio on usbaudio2.sys. With the Debug worker's TestSound files
// the tones are exact and silent in the room; then an inaudible tone goes through the Mac's real output, with the
// microphone off and macOS never asked; the Mac's real input only where macOS already allows the worker.
extension IntegrationTests.Windows {
    static let soundFolder = #"C:\Users\Public\osmates-sound"#

    // Select OSMates Audio, require the playback and recording defaults to use it, and establish unity gain.
    static let soundSetUp = #"""
        $ErrorActionPreference = 'Stop'
        Add-Type -TypeDefinition @'
        using System; using System.Runtime.InteropServices;
        [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] class MMDeviceEnumerator {}
        [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IMMDeviceEnumerator {
          [PreserveSig] int EnumAudioEndpoints(int flow, uint state, out IMMDeviceCollection devices);
          [PreserveSig] int GetDefaultAudioEndpoint(int flow, int role, out IMMDevice device);
        }
        [ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IMMDeviceCollection {
          [PreserveSig] int GetCount(out uint count);
          [PreserveSig] int Item(uint index, out IMMDevice device);
        }
        [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IMMDevice {
          [PreserveSig] int Activate(ref Guid iid, int context, IntPtr parameters, [MarshalAs(UnmanagedType.IUnknown)] out object endpoint);
          [PreserveSig] int OpenPropertyStore(uint access, out IPropertyStore store);
          [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
        }
        [StructLayout(LayoutKind.Sequential)] struct PropertyKey { public Guid format; public uint id; }
        [StructLayout(LayoutKind.Explicit, Size=24)] struct PropVariant {
          [FieldOffset(0)] public ushort type;
          [FieldOffset(8)] public IntPtr text;
        }
        [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IPropertyStore {
          [PreserveSig] int GetCount(out uint count);
          [PreserveSig] int GetAt(uint index, out PropertyKey key);
          [PreserveSig] int GetValue(ref PropertyKey key, out PropVariant value);
        }
        [ComImport, Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IAudioEndpointVolume {
          [PreserveSig] int RegisterControlChangeNotify(IntPtr callback);
          [PreserveSig] int UnregisterControlChangeNotify(IntPtr callback);
          [PreserveSig] int GetChannelCount(out uint count);
          [PreserveSig] int SetMasterVolumeLevel(float level, ref Guid context);
          [PreserveSig] int SetMasterVolumeLevelScalar(float level, ref Guid context);
          [PreserveSig] int GetMasterVolumeLevel(out float level);
          [PreserveSig] int GetMasterVolumeLevelScalar(out float level);
          [PreserveSig] int SetChannelVolumeLevel(uint channel, float level, ref Guid context);
          [PreserveSig] int SetChannelVolumeLevelScalar(uint channel, float level, ref Guid context);
          [PreserveSig] int GetChannelVolumeLevel(uint channel, out float level);
          [PreserveSig] int GetChannelVolumeLevelScalar(uint channel, out float level);
          [PreserveSig] int SetMute([MarshalAs(UnmanagedType.Bool)] bool mute, ref Guid context);
          [PreserveSig] int GetMute([MarshalAs(UnmanagedType.Bool)] out bool mute);
          [PreserveSig] int GetVolumeStepInfo(out uint step, out uint count);
          [PreserveSig] int VolumeStepUp(ref Guid context);
          [PreserveSig] int VolumeStepDown(ref Guid context);
          [PreserveSig] int QueryHardwareSupport(out uint mask);
          [PreserveSig] int GetVolumeRange(out float minimum, out float maximum, out float increment);
        }
        public static class OSMatesVolume {
          [DllImport("ole32.dll")] static extern int PropVariantClear(ref PropVariant value);
          // As FAILED() does: SetMute answers S_FALSE when the endpoint already has that state.
          static void Check(int result, string operation) {
            if (result < 0) throw new InvalidOperationException(operation + " HRESULT 0x" + result.ToString("X8"));
          }
          static string Name(IMMDevice device) {
            IPropertyStore store;
            Check(device.OpenPropertyStore(0, out store), "OpenPropertyStore");
            try {
              var key = new PropertyKey { format = new Guid("A45C254E-DF1C-4EFD-8020-67D146A850E0"), id = 14 };
              PropVariant value;
              Check(store.GetValue(ref key, out value), "GetValue FriendlyName");
              try {
                if (value.type != 31) throw new InvalidOperationException("FriendlyName is not a string");
                return Marshal.PtrToStringUni(value.text);
              } finally { Check(PropVariantClear(ref value), "PropVariantClear"); }
            } finally { Marshal.ReleaseComObject(store); }
          }
          public static void Unity(int flow) {
            var enumerator = (IMMDeviceEnumerator)new MMDeviceEnumerator();
            IMMDeviceCollection devices = null;
            IMMDevice selected = null;
            object endpoint = null;
            try {
              Check(enumerator.EnumAudioEndpoints(flow, 1, out devices), "EnumAudioEndpoints");
              uint count;
              Check(devices.GetCount(out count), "GetCount");
              string wanted = flow == 0 ? "Speakers (OSMates Audio)" : "Microphone (OSMates Audio)";
              for (uint index = 0; index < count; index++) {
                IMMDevice device;
                Check(devices.Item(index, out device), "Item");
                try {
                  string name = Name(device);
                  Console.WriteLine("endpoint: " + name);
                  if (name != wanted) continue;
                  if (selected != null) throw new InvalidOperationException("More than one " + wanted);
                  selected = device;
                  device = null;
                } finally { if (device != null) Marshal.ReleaseComObject(device); }
              }
              if (selected == null) throw new InvalidOperationException("Missing " + wanted);
              string id;
              Check(selected.GetId(out id), "GetId selected");
              for (int role = 0; role < 2; role++) {
                IMMDevice defaultDevice;
                Check(enumerator.GetDefaultAudioEndpoint(flow, role, out defaultDevice), "GetDefaultAudioEndpoint");
                try {
                  string defaultId;
                  Check(defaultDevice.GetId(out defaultId), "GetId default");
                  if (defaultId != id) throw new InvalidOperationException("Default endpoint differs from " + wanted);
                } finally { Marshal.ReleaseComObject(defaultDevice); }
              }
              var iid = typeof(IAudioEndpointVolume).GUID;
              Check(selected.Activate(ref iid, 23, IntPtr.Zero, out endpoint), "Activate IAudioEndpointVolume");
              var volume = (IAudioEndpointVolume)endpoint;
              float minimum, maximum, increment, actual;
              Check(volume.GetVolumeRange(out minimum, out maximum, out increment), "GetVolumeRange");
              Console.WriteLine(wanted + " id=" + id + " range=" + minimum + ".." + maximum + " step=" + increment + " dB");
              if (minimum > 0 || maximum < 0) throw new InvalidOperationException("Endpoint cannot provide 0 dB");
              var none = Guid.Empty;
              Check(volume.SetMute(false, ref none), "SetMute");
              bool muted;
              Check(volume.GetMute(out muted), "GetMute");
              if (muted) throw new InvalidOperationException("Endpoint stayed muted");
              Check(volume.SetMasterVolumeLevel(0, ref none), "SetMasterVolumeLevel");
              Check(volume.GetMasterVolumeLevel(out actual), "GetMasterVolumeLevel");
              Console.WriteLine(wanted + " readback=" + actual + " dB");
              if (actual != 0) throw new InvalidOperationException("Endpoint did not retain 0 dB");
            } finally {
              if (endpoint != null) Marshal.ReleaseComObject(endpoint);
              if (selected != null) Marshal.ReleaseComObject(selected);
              if (devices != null) Marshal.ReleaseComObject(devices);
              Marshal.ReleaseComObject(enumerator);
            }
          }
        }
        '@
        New-Item -ItemType Directory -Force 'C:\Users\Public\osmates-sound' | Out-Null
        $consent = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone'
        New-Item -Force "$consent\NonPackaged" | Out-Null
        Set-ItemProperty $consent Value Allow
        Set-ItemProperty "$consent\NonPackaged" Value Allow
        [OSMatesVolume]::Unity(0)
        [OSMatesVolume]::Unity(1)
        """#

    // A recording of `milliseconds` from the default input through MCI's waveaudio, 48 kHz 16-bit mono.
    static func recording(milliseconds: Int, into path: String) -> String {
        """
        $ErrorActionPreference = 'Stop'
        Add-Type -Name Mci -Namespace OSMates -MemberDefinition '[DllImport("winmm.dll", CharSet = CharSet.Unicode)] public static extern int mciSendString(string command, System.Text.StringBuilder result, int length, IntPtr callback);'
        function Send($command) { $code = [OSMates.Mci]::mciSendString($command, $null, 0, [IntPtr]::Zero); if ($code -ne 0) { throw "$command ended with $code" } }
        Send 'open new type waveaudio alias osmatesrec'
        Send 'set osmatesrec bitspersample 16 channels 1 samplespersec 48000 bytespersec 96000 alignment 2'
        Send 'record osmatesrec'
        Start-Sleep -Milliseconds \(milliseconds)
        Send 'save osmatesrec \(path)'
        Send 'close osmatesrec'
        """
    }

    static func playing(_ path: String) -> String {
        "(New-Object Media.SoundPlayer '\(path)').PlaySync()"
    }

    func checksTheSound(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let id = try run.configuration().id
        let defaults = URL(filePath: "/usr/bin/defaults")
        let (domain, key) = IntegrationTests.HypervisorEngine.testSound
        let folder = environment.workDirectory.appending(path: "\(name)-sound", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let issuesBefore = StepLedger.current?.currentIssueCount ?? 0
        var finished = false
        defer {
            if finished && (StepLedger.current?.currentIssueCount ?? 0) == issuesBefore {
                try? FileManager.default.removeItem(at: folder)
            } else {
                print("Sound files kept at \(folder.path)")
                for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))
                    ?? []
                {
                    if let data = try? Data(contentsOf: file) {
                        Attachment.record(data, named: file.lastPathComponent)
                    }
                }
            }
        }
        defer {
            _ = try? environment.run(defaults, "delete", domain, key)
            _ = try? environment.run(environment.cli, "vm", "set", name, "--mute", "--no-microphone")
        }
        let started = Date.now
        func desktop(_ script: String) throws -> String {
            try environment.guestOutput(
                name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command", script)
        }
        // As a job of osmatesd's, so that the step goes on while Windows plays.
        func detached(_ script: String) throws {
            try environment.run(
                environment.cli, "vm", "exec", name, "--desktop", "--detach", "--", "powershell.exe", "-NoProfile",
                "-Command", script)
        }
        func system(_ script: String) throws -> String {
            try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", script)
        }
        func sound() throws -> SoundStatus {
            try #require(try environment.info(of: name).sound)
        }
        func copy(_ data: Data, to file: String) throws {
            let local = folder.appending(path: file)
            try data.write(to: local)
            try environment.run(environment.cli, "vm", "copy", local.path, "\(name):\(Self.soundFolder)\\")
        }
        // MCI starts with a few silent buffers. Each recording's summary locates samples a recording with the
        // microphone off should not have.
        func copiedBack(_ path: String, as label: String) throws -> [Int16] {
            let local = folder.appending(path: "recording-\(UUID().uuidString.prefix(6)).wav")
            try environment.run(environment.cli, "vm", "copy", "\(name):\(path)", local.path)
            let samples = Array(SoundSignal.waveSamples(try Data(contentsOf: local)).dropFirst(4800))
            print("Recording, \(label): \(SoundSignal.summary(samples))")
            return samples
        }
        func recorded(milliseconds: Int, as label: String) throws -> [Int16] {
            let path = "\(Self.soundFolder)\\recording.wav"
            _ = try desktop(Self.recording(milliseconds: milliseconds, into: path))
            return try copiedBack(path, as: label)
        }
        func output() throws -> [Int16] {
            SoundSignal.samples((try? Data(contentsOf: folder.appending(path: "output.raw"))) ?? Data())
        }
        // The worker logs, as each microphone stream ends, what it sent while the microphone was off, and how much of
        // that was not zero. Windows' recording of those zeros has had samples of +1 and -1 at the same places in every
        // run, which its conversion to 16 bits would make. So once the worker shows it sent only zeros, an off
        // recording is judged by its peak, at or below -90 dBFS (1 of 32768); before that it must be all zeros.
        var sentOnlyZeros: Bool?
        func offStreams(since start: Date) throws -> [(frames: Int, notZero: Int)] {
            let log = try environment.run(
                environment.cli, "vm", "logs", name, "--source", "worker", "--bytes", "\(1 << 20)")
            let time = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
            return log.split(separator: "\n").compactMap { line -> (frames: Int, notZero: Int)? in
                guard
                    let match = line.firstMatch(
                        of: /^(\S+) .*The microphone's stream sent (\d+) frames while off, (\d+) not zero/),
                    let at = try? time.parse(String(match.output.1)), at >= start,
                    let frames = Int(match.output.2), let notZero = Int(match.output.3)
                else { return nil }
                return (frames: frames, notZero: notZero)
            }
        }
        func silent(_ samples: [Int16], recordedFrom start: Date, as label: String) async throws -> Bool {
            var streams: [(frames: Int, notZero: Int)] = []
            _ = try await environment.eventually(timeout: .seconds(15)) {
                streams = try offStreams(since: start)
                return !streams.isEmpty
            }
            print("Recording, \(label): the microphone's streams that ended since, sent while off \(streams)")
            for stream in streams {
                #expect(stream.notZero == 0, "\(label): \(stream.notZero) of \(stream.frames) frames sent not zero")
            }
            if streams.contains(where: { $0.notZero > 0 }) {
                sentOnlyZeros = false
            } else if sentOnlyZeros == nil, streams.contains(where: { $0.frames > 0 }) {
                sentOnlyZeros = true
            }
            return sentOnlyZeros == true ? SoundSignal.peak(samples) <= -90 : samples.allSatisfy { $0 == 0 }
        }
        func silentlyRecorded(as label: String) async throws -> Bool {
            let start = Date.now
            return try await silent(try recorded(milliseconds: 2000, as: label), recordedFrom: start, as: label)
        }

        // (1) The function on usbaudio2.inf and both endpoints, the machine muted with its microphone off.
        let devices = try system(
            #"Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -like 'USB\VID_1209&PID_0004&MI_00*' -or $_.Class -eq 'AudioEndpoint' } | ForEach-Object { "$($_.FriendlyName)|$($_.Status)|$((Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName DEVPKEY_Device_DriverInfPath).Data)" }"#
        )
        #expect(devices.contains("usbaudio2.inf"), "\(devices)")
        #expect(devices.contains("Speakers (OSMates Audio)|OK") && devices.contains("Microphone (OSMates Audio)|OK"))
        try environment.run(environment.cli, "vm", "set", name, "--mute", "--no-microphone")
        let first = try sound()
        #expect(first.settings == .quiet && first.microphone == .off, "\(first)")
        print("macOS's answer for the worker: \(first.access.map(\.rawValue) ?? "none")")

        // (2) Through the test files: 3 s of 1 kHz at -6 dBFS.
        try SoundSignal.raw(SoundSignal.tone(frequency: 440, peak: -12, seconds: 3)).write(
            to: folder.appending(path: "input.raw"))
        try environment.run(defaults, "write", domain, key, "-dict-add", id.description, folder.path)
        try environment.run(environment.cli, "vm", "set", name, "--no-mute")
        let endpoints = try environment.exec(
            name, ["powershell.exe", "-NoProfile", "-Command", Self.soundSetUp], options: ["--desktop"])
        Attachment.record(endpoints.standardOutput, named: "sound-endpoints.txt")
        Attachment.record(endpoints.standardError, named: "sound-endpoints-stderr.txt")
        print("Endpoints: \(String(decoding: endpoints.standardOutput, as: UTF8.self))")
        try #require(endpoints.exitCode == 0, "\(String(decoding: endpoints.standardError, as: UTF8.self))")
        try copy(
            SoundSignal.wave(SoundSignal.tone(frequency: 1000, peak: -6, seconds: 3, channels: 2), channels: 2),
            to: "tone.wav")
        func playsTheTone(_ label: String) throws {
            let before = try output().count
            _ = try desktop(Self.playing("\(Self.soundFolder)\\tone.wav"))
            Thread.sleep(forTimeInterval: 0.5)
            let channel = SoundSignal.channel(Array(try output().dropFirst(before)), 0, of: 2)
            let left = SoundSignal.sounding(channel)
            let frequency = SoundSignal.frequency(of: left)
            let rms = SoundSignal.rms(left)
            let played = SoundSignal.playedFrames(channel)
            print("\(label): \(played) frames, \(left.count) above 2, \(frequency) Hz, RMS \(rms) dBFS")
            // Where the tone starts and ends among the output's frames, to tell a frame lost at an edge from one inside.
            let start = channel.firstIndex { abs(Int($0)) > 2 } ?? 0
            let end = channel.lastIndex { abs(Int($0)) > 2 } ?? 0
            print(
                "\(label): \(channel.count) output frames, the tone from \(start) to \(end); its first frames "
                    + "\(channel.dropFirst(max(start - 2, 0)).prefix(5)), its last \(channel.prefix(end + 3).suffix(5))"
            )
            #expect(abs(frequency - 1000) <= 1, "\(label): \(frequency) Hz")
            #expect(abs(rms + 9.03) <= 0.5, "\(label): RMS \(rms) dBFS")
            #expect(played >= 144_000, "\(label): \(played) frames from the zero before the tone, \(left.count) above")
            #expect(try sound().missedServices == 0, "\(label)")
        }
        try playsTheTone("quiet Mac")
        // (2b) The same with a busy default-QoS thread on every processor of the Mac, as the disk step loads it.
        try HostLoad.during { try playsTheTone("loaded Mac") }

        // (3) to (5): off records silence, on records the Mac's side, off again silence.
        #expect(try await silentlyRecorded(as: "off"), "the microphone is off")
        let microphoneOn = try environment.lastEvent(of: name)
        try environment.run(environment.cli, "vm", "set", name, "--microphone")
        let heard = try recorded(milliseconds: 2000, as: "on")
        print("Recorded \(SoundSignal.frequency(of: heard)) Hz at \(SoundSignal.peak(heard)) dBFS")
        #expect(abs(SoundSignal.frequency(of: heard) - 440) <= 1)
        #expect(abs(SoundSignal.peak(heard) + 12) <= 1)
        // Live while Windows recorded; idle 2 s after, which the copy back can take.
        #expect(try environment.event("the microphone is live", of: name, after: microphoneOn) != nil)
        try environment.run(environment.cli, "vm", "set", name, "--no-microphone")
        #expect(try await silentlyRecorded(as: "off again"), "the microphone is off again")
        // Each stream's first TD as Windows wrote it: its flags decide how a short IN packet's length reaches the
        // driver.
        let streams = try environment.run(
            environment.cli, "vm", "logs", name, "--source", "worker", "--bytes", "\(1 << 20)"
        ).split(separator: "\n").filter { $0.contains("starts a stream") }
        print("xHCI streams:\n\(streams.joined(separator: "\n"))")

        // (6) Suspended while Windows plays, it plays on after the resume.
        try copy(
            SoundSignal.wave(SoundSignal.tone(frequency: 1000, peak: -6, seconds: 20, channels: 2), channels: 2),
            to: "long.wav")
        try detached(Self.playing("\(Self.soundFolder)\\long.wav"))
        try await Task.sleep(for: .seconds(3))
        try environment.run(environment.cli, "vm", "suspend", name)
        try await run.waitUntilStopped()
        let suspendedAt = try output().count
        try environment.run(environment.cli, "vm", "start", name, "--no-window")
        let resumed = Date.now
        #expect(
            try await environment.eventually(timeout: .seconds(60)) { try output().count > suspendedAt + 48_000 },
            "the output grows again")
        let again = Date.now.timeIntervalSince(resumed)
        print("The output grew again \(again) s after the start.")
        #expect(again <= 5, "\(again) s")
        try await Task.sleep(for: .seconds(20))
        try playsTheTone("after the resume")

        // (7) The Mac's real output, at -78 dBFS, with no microphone request: 30 s after Windows falls silent the
        // output closes and nothing keeps the Mac from idle sleep for the worker; the mute stops a playing output.
        try environment.run(defaults, "delete", domain, key)
        try copy(
            SoundSignal.wave(SoundSignal.tone(frequency: 1000, amplitude: 4, seconds: 20, channels: 2), channels: 2),
            to: "quiet.wav")
        // Step 6's output to the test files stays open on zeros for 30 s, and no other opens before it closes.
        try #require(
            try await environment.eventually(timeout: .seconds(32)) { try sound().output?.device == nil },
            "the output to the test files closes")
        let coreAudio = Date.now
        try detached(Self.playing("\(Self.soundFolder)\\quiet.wav"))
        #expect(
            try await environment.eventually(timeout: .seconds(10), every: .milliseconds(250)) {
                try sound().output?.device != nil
            }, "vm info names the Mac's output")
        // The output opens on the tone's first frame, and Windows falls silent 20 s later. 30 s after that, with 2 s for
        // the gate's tick and `vm info`, the output is closed and the worker holds no assertion against idle sleep.
        let toneStarted = Date.now
        let deadline = toneStarted.addingTimeInterval(20 + 30 + 2)
        func untilDeadline() -> Duration { .seconds(max(0, deadline.timeIntervalSinceNow)) }
        try await Task.sleep(for: .seconds(3))
        let playing = try sound()
        print("Core Audio: \(playing)")
        let processes = try environment.run(URL(filePath: "/bin/ps"), "-A", "-o", "pid=,%cpu=,command=")
        let worker = processes.split(separator: "\n").filter {
            $0.contains("OSMatesWorker") && $0.contains(id.description)
        }
        print("The worker while Windows plays: \(worker.joined(separator: "; "))")
        let workerPID = try #require(worker.first.flatMap { Int32($0.split(separator: " ").first ?? "") })
        let latency = try #require(playing.output?.latency)
        #expect(latency.osmates <= .milliseconds(25), "\(latency)")
        #expect((playing.output?.underruns ?? 0) <= 2)
        #expect(playing.missedServices == 0)
        #expect(try await silentlyRecorded(as: "off while the Mac plays"), "the microphone is off")
        #expect(
            try await environment.eventually(timeout: untilDeadline(), every: .milliseconds(250)) {
                try sound().output?.device == nil
            }, "the output closes 30 s after Windows falls silent")
        print("The Mac's output closed \(Date.now.timeIntervalSince(toneStarted) - 20) s after the tone ended.")
        var assertions = ""
        let released = try await environment.eventually(timeout: untilDeadline(), every: .milliseconds(250)) {
            assertions = try environment.run(URL(filePath: "/usr/bin/pmset"), "-g", "assertions")
            return PowerAssertions.idleSleep(in: assertions, for: workerPID).isEmpty
        }
        #expect(released, "30 s after Windows falls silent: \(assertions)")
        try detached(Self.playing("\(Self.soundFolder)\\quiet.wav"))
        #expect(try await environment.eventually(timeout: .seconds(10)) { try sound().output?.device != nil })
        try environment.run(environment.cli, "vm", "set", name, "--mute")
        #expect(
            try await environment.eventually(timeout: .seconds(1)) { try sound().output?.device == nil },
            "the mute stops the Mac's output")
        // Reads of macOS's answer, as each `vm info` makes, are preflights that ask nobody.
        let log = try IntegrationEnvironment.run(
            URL(filePath: "/usr/bin/log"), PrivacyLog.showArguments(since: started))
        #expect(
            PrivacyLog.requests(
                in: log, by: PrivacyLog.osmatesdAndWorkers, for: ["kTCCServiceMicrophone"], preflights: false
            ).isEmpty,
            "no worker asked for the microphone since \(started), Core Audio since \(coreAudio)")

        // (8) The Mac's real input, only where macOS already allows the worker: it never asks here.
        guard try sound().access == .granted, CoreAudioSound.hasInput else {
            print("Step 8 skipped: macOS has not allowed the worker the microphone, or the Mac has no input.")
            finished = true
            return
        }
        try environment.run(environment.cli, "vm", "set", name, "--microphone")
        let path = "\(Self.soundFolder)\\real.wav"
        try detached(Self.recording(milliseconds: 12_000, into: path))
        #expect(
            try await environment.eventually(timeout: .seconds(10)) { try sound().microphone == .live },
            "live while Windows records")
        // The worker's count lies between the asking and the answer of each `vm info`.
        func inputFrames() throws -> (frames: UInt64, asked: Date, answered: Date) {
            let asked = Date.now
            let frames = try sound().input?.frames ?? 0
            return (frames, asked, Date.now)
        }
        let start = try inputFrames()
        try await Task.sleep(for: .seconds(6))
        let end = try inputFrames()
        let counted = Double(end.frames - start.frames)
        let slowest = counted / end.answered.timeIntervalSince(start.asked)
        let fastest = counted / end.asked.timeIntervalSince(start.answered)
        print("Real input: \(Int(slowest)) to \(Int(fastest)) frames a second")
        #expect(slowest <= 48_480 && fastest >= 47_520, "\(slowest) to \(fastest) frames a second")
        var real: [Int16] = []
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                guard let copied = try? copiedBack(path, as: "the Mac's input") else { return false }
                real = copied
                return true
            }, "the recording ends")
        #expect(!real.allSatisfy { $0 == 0 }, "the Mac's microphone reached Windows")
        try environment.run(environment.cli, "vm", "set", name, "--no-microphone")
        #expect(try await environment.eventually(timeout: .seconds(2)) { try sound().microphone == .off })
        finished = true
    }
}

extension IntegrationTests.Windows {
    typealias CoreAudioSound = IntegrationTests.CoreAudioSound
}
