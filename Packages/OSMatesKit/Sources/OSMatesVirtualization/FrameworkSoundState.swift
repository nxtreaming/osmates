import OSMatesDomain

// A Virtualization machine's sound: the settings for its next start beside the streams this run has, which nothing
// changes while it runs (ADR-0144).
struct FrameworkSoundState: Hashable, Sendable {
    var settings: SoundSettings
    // As the worker built it, its source included.
    let thisRun: FrameworkSound
    var agentDrives = false
    // Nil without a sound host to read it from.
    var access: MicrophoneAccess?

    init(settings: SoundSettings, thisRun: FrameworkSound, access: MicrophoneAccess? = nil) {
        self.settings = settings
        self.thisRun = thisRun
        self.access = access
    }

    var microphone: MicrophoneState {
        thisRun.microphone(setting: settings.microphone, agentDrives: agentDrives, access: access)
    }

    var report: SoundReport {
        SoundReport(settings: settings, thisRun: thisRun, microphone: microphone, access: access)
    }

    var status: SoundStatus {
        SoundStatus(settings: settings, thisRun: thisRun, microphone: microphone, access: access)
    }

    // macOS asks when the framework opens the Mac's input, so its answer is read again until it comes.
    var watchesAccess: Bool {
        thisRun.source == true && access == .undetermined
    }
}
