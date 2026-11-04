# macOS machines

Run a clean copy of macOS from Apple's own restore image. macOS machines run on Apple's Virtualization.framework, two at a time.

## Install macOS

```sh
echo "$PASSWORD" | osmates vm create mac --image macos --password-stdin
osmates vm start mac
```

Without `--ipsw`, OSMates downloads Apple's newest restore image for your Mac. `--ipsw` installs an IPSW file you have instead.

For macOS 27 or later, `--password-stdin` is required. The machine then boots once to create your account and install the guest agent. That account signs in by itself. `vm create` returns with the machine stopped, ready for `vm exec` and `vm copy`.

Remote Login stays off unless you pass `--remote-login`.

## Move macOS from another app

Bring a macOS machine over from another Mac app built on Virtualization.framework. OSMates reads a folder with `HardwareModel`, `MachineIdentifier`, `AuxiliaryStorage` and `Disk.img`, as Apple's sample code writes it, and a bundle whose `config.plist` has the Apple backend. Other layouts aren't read.

```sh
osmates vm import --check ~/Machines/VM.bundle
echo "$PASSWORD" | osmates vm import ~/Machines/VM.bundle --password-stdin --user dat
```

- Your Mac must run the hardware model the machine was installed with; OSMates checks it before anything is copied.
- The machine keeps its machine identifier. Don't run it in its app, or another copy of it here, while it runs: the one that starts second gets a new identity, and iCloud in it asks you to sign in again. `--new-identity` gives it a new identifier, and iCloud asks for your Apple Account again.
- An ASIF disk converts with the rest; its size shows once converted. A suspended machine, or one with snapshot layers beside its disk, is refused until its app resumes and shuts it down, or merges them.
- Its agent installs from My Shared Files: sign in and run OSMates Agent.pkg. macOS 12 doesn't mount that share; copy `OSMates Agent.pkg` from `OSMates.app/Contents/Resources/MacGuestTools` into the machine another way, such as a download or AirDrop, and run it there.
- The password is optional, for `osmates vm sign-in`.

## Language, region, time zone and keyboard

A new machine of macOS 27 or later starts in your Mac's languages, region and time zone, with your Mac's keyboard layouts from Apple, the one you used last selected. Choose others in the creator's Language & Region section, or when you create it:

```sh
echo "$PASSWORD" | osmates vm create mac --image macos --password-stdin \
  --language en-US,en-GB --region GB --time-zone Europe/London --keyboard Dvorak
```

`--keyboard` takes up to eight of Apple's layouts by ID, such as `Dvorak` or `com.apple.keylayout.French`, the first one in use. ABC comes along when none of them types Latin letters, and takes one of the eight places. Input methods and other vendors' layouts are yours to add in the machine's System Settings, and so are the login window's keyboard and number or date formats. A machine an agent makes types on U.S.

The machine's first boot sets them, and they show from its first start. `osmates vm info` says what the guest reads now and what its set-up set, and an agent reads the same in `vm_info` without admin rights. An IPSW older than macOS 27 asks in Setup Assistant instead.

OSMates types an agent's text and shortcuts on the guest's layout, reading it from your Mac's copy of that layout, so `vm type` and ⌘O work on Dvorak or French. Under an input method, or on a layout your Mac doesn't have, text is pasted instead, and at the login window of a machine set up with a layout other than U.S. or ABC, sign in at the machine's window.

## Run two macOS machines at once

Virtualization.framework runs at most two macOS machines at once, those of every app on your Mac. A third start is refused with the names of the two that run, before anything is saved or launched. Wait to Start in the app, or `--queue`, has it wait instead:

```sh
osmates vm start mac3 --queue
```

A machine that waits shows Waiting to Start, and Cancel Start, or `vm stop`, takes it out of the line. Once one of the two stops, the first in line starts. A stopped machine whose window stays doesn't count. Agents' starts and runs wait by themselves, and so does a creation's installation. When another app runs macOS machines, OSMates says so and doesn't wait for them.

## Install an older macOS

An IPSW older than macOS 27 runs Setup Assistant at the first start. Once you're through it, open `/Volumes/My Shared Files` in the guest and install `OSMates Agent.pkg`. After that, `vm exec` and `vm copy` work there. Once the agent answers, the next start no longer shares that folder. It's shared again after a run in which the agent never answered.

## Change the display

The display is 2880x1800 at 200%: a window of 1440x900 points, which a Retina screen shows pixel for pixel. Dragging the window asks macOS for a display made for the window's screen. `vm resize` keeps the display's density:

```sh
osmates vm resize mac 1600x1000
```

## Sign in

macOS doesn't say whether its screen is locked. Pass `--locked` when it shows the lock screen:

```sh
osmates vm sign-in mac --locked
```

## Let agents read the controls

`osmates vm elements` and the `screen_elements` tool read macOS's controls through the guest agent. That works once a person at the machine allows OSMates Agent, when macOS asks or in System Settings > Privacy & Security > Device Control and Data Access (Accessibility before macOS 27). Clones of the machine keep that answer. An agent leaves the request to you.

## Use iCloud

iCloud and your Apple Account work in a macOS machine installed from macOS 15 or later. They go by what the machine was installed from and the Mac it runs on, so an update inside the machine doesn't change that. OSMates never signs in to your Apple Account, and tells agents that only you can.

- **A clone.** It gets a new machine identifier, and iCloud in it may ask for your Apple Account again. `vm clone` says so.
- **Another Mac.** A machine you copy to another Mac, by hand or with Migration Assistant, gets a new identity there, and iCloud in it asks you to sign in again.
- **Two copies at once.** When two copies of the same machine run at once, the one that starts second gets a new identity, and iCloud in it asks you to sign in again.
- **A Mac that doesn't run its hardware model.** A machine starts only on a Mac that runs the Mac hardware model it was installed with. Otherwise OSMates says so before it starts anything, and names both macOS versions when they differ. Update this Mac, start the machine on the Mac it was installed on, or make a new macOS machine.

Apple explains these rules in [Using iCloud with macOS virtual machines](https://developer.apple.com/documentation/virtualization/using-icloud-with-macos-virtual-machines). For iCloud itself, see the [iCloud User Guide](https://support.apple.com/guide/icloud/welcome/icloud).

## Hear and record sound

A macOS machine plays through your Mac's default output, and records from its default input when you allow it. Mute a machine, or turn its microphone on, from the Sound button in its window, Machine > Sound, the Sound pane of Machine Settings, or the command line:

```sh
osmates vm set mac --no-mute
osmates vm set mac --microphone
```

A change applies from the machine's next start: a running machine keeps the sound it started with until it shuts down. Turned off while it runs, the microphone still reaches the machine until then; Pause holds the guest. A suspended machine resumes with the sound it was suspended with. `osmates vm info mac` shows the settings and what this run plays and records.

- The microphone is off on every new machine and clone, and the machine records silence. With it on, your Mac asks once whether OSMates may use your microphone, when a run first opens your Mac's input at the machine's next start. With no input on your Mac, the machine records silence and `osmates vm info` says the microphone is unavailable. You can change that answer in System Settings > Privacy & Security > Microphone on your Mac.
- No agent drives the machine while its run hears your microphone, or while it is suspended from such a run: turn the microphone off and restart the machine first, or start a suspended machine from its disk: `osmates vm stop mac --discard`, then `osmates vm start mac`. A run started while an agent's session holds the machine records silence, also after the session ends.
- Machines that agents make or clone, and throwaway runs, start muted.
- OSMates doesn't show how loud the guest plays, and doesn't pick another device: the machine plays and records through your Mac's default output and input.

## Use a disc

A disc mounts in the guest under `/Volumes` with its label, as a USB disk. Eject it in Finder in the guest before Eject in OSMates; otherwise macOS says the disk wasn't ejected properly. After a resume or a snapshot revert, macOS mounts it again. The disc has to be on your Mac's own disk: move an image on an external volume to your Mac first.

## Update macOS inside a machine

Take a snapshot first. Some updates inside a machine leave macOS at a black screen: see [known issues](known-issues.md#updating-macos-inside-a-machine-can-leave-it-stuck).

Apple's own limits for macOS machines, such as iCloud, are in [What isn't there yet](not-yet.md#apple-sets-these-limits).
