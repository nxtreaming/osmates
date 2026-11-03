# Probe: sound for a macOS machine on Virtualization.framework

A single-file program for the probes of MG-14
([ADR-0144](../../../adr/0144-a-macos-machine-on-virtualization-plays-and-records-with-the-sound-it-started-with.md)):
it boots a macOS machine's bundle with the devices `VirtualMachineConfigurationBuilder` gives it, plus the design's
sound devices, talks to the guest agent over vsock, and reads Core Audio's process objects on the Mac. It is evidence,
not product code.

Build it with `swiftc -O -o .build/mg14-sound docs/spikes/probes/mg14-sound/mg14-sound.swift` and sign it with
`codesign --force --sign - --entitlements docs/spikes/probes/mg14-sound/ent.plist .build/mg14-sound`.

| Arguments | Does |
|---|---|
| `config <bundle>` | `validate()` and `validateSaveRestoreSupport()` of each variant's configuration |
| `synthetic-config <folder>` | the same on a new Mac platform made from the catalog entry of the latest supported restore image |
| `run <bundle> <variant> <work> [restore=<file>]` | boots the variant, or restores a save into it and resumes, then runs the lines of `<work>/cmd` |
| `coreaudio [ms]` | the default devices and every process object that runs input or output, or is Virtualization's |
| `mic-status` | the program's microphone authorization, read without asking |

Variants: `none` (no audio device), `play` (one `VZVirtioSoundDeviceConfiguration` with an input stream without a
source and an output stream with `VZHostAudioOutputStreamSink`), `muted` (the same device without a sink) and `split`
(two devices, as Apple's Linux sample has). No variant has a `VZHostAudioInputStreamSource`: the program never opens
the Mac's input.

`run` reads lines `<n> <verb> <arguments>` from `<work>/cmd` and prints `DONE <n>` or `FAIL <n>`: `connect`, `sh` and
`bg` (`<id> <root|user:name|desktop:name> <timeout s> <script file>`, through `process/start`), `reap`, `reapid`,
`pull`, `tree`, `act`, `validate`, `save` (pause, save, stop, as a suspend does), `stop` (the agent's `power/off`, else the framework's stop request), `state` and `quit`. The
machine must have run once on OSMates since it was cloned, so that its next cold boot has no tools share.
