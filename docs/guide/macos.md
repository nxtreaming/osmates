# macOS machines

Install a clean copy of macOS from Apple's restore image, or bring over an existing machine. You can run two macOS machines at once on your Mac.

## Install macOS

1. Choose File > New Machine…, select macOS from Apple and click Continue.
2. Name the machine and fill in Password and Verify for its account.
3. Check Language & Region and the machine's resources.
4. Click Create. OSMates downloads Apple's newest restore image for your Mac.
5. Start the machine when creation finishes.

For macOS 27 or later, creation boots the machine once to set up your account and install the guest agent. It finishes with the machine stopped. Your account signs in automatically when you start it, ready for `vm exec` and `vm copy`.

From Terminal, with `PASSWORD` set to your chosen password:

```sh
printf '%s\n' "$PASSWORD" | osmates vm create mac --image macos --password-stdin
osmates vm start mac
```

`--password-stdin` is required for macOS 27 or later. Add `--ipsw <file>` to use a restore image you already have. Remote Login stays off unless you add `--remote-login`.

## Choose language, region, time zone and keyboard

For macOS 27 or later, the creation form starts with your Mac's languages, region, time zone and Apple keyboard layouts. The last layout you used is selected. Change them in Language & Region, or use:

```sh
printf '%s\n' "$PASSWORD" | osmates vm create mac --image macos --password-stdin \
    --language en-US,en-GB --region GB --time-zone Europe/London --keyboard Dvorak
```

`--keyboard` accepts up to eight Apple layout IDs, such as `Dvorak` or `com.apple.keylayout.French`. The first is selected. If none types Latin letters, ABC takes one of the eight places. Machines created by agents use U.S.

Add input methods and other vendors' layouts inside the machine's System Settings. Set the login window's keyboard and number or date formats there too.

These choices apply during setup and appear at the first start. `osmates vm info mac` shows both the setup choices and the current guest settings. The `vm_info` MCP tool reads them without administrator rights. Older restore images ask you in Setup Assistant instead.

### Type on another keyboard layout

OSMates reads the guest's layout from your Mac's copy. Text and shortcuts, including `vm type` and ⌘O, follow layouts such as Dvorak or French.

With an input method or a layout your Mac lacks, OSMates pastes text instead. At the login window, sign in through the machine window if setup used a layout other than U.S. or ABC.

## Install an older macOS

1. In New Machine, select macOS from an IPSW File…, click Continue and choose the older restore image.
2. Review the settings, click Create and wait for installation to finish.
3. Start the machine and complete Setup Assistant.
4. In the guest, open `/Volumes/My Shared Files` and install `OSMates Agent.pkg`.

After installation, `vm exec` and `vm copy` work. Once the agent answers, the next start removes that shared folder. It returns after a run where the agent never answered.

macOS 12 doesn't mount this share. Copy `OSMates Agent.pkg` from `OSMates.app/Contents/Resources/MacGuestTools` into the guest another way, such as AirDrop or a download, then install it.

## Move macOS from another app

You can import machines made with Apple's Virtualization framework. OSMates accepts these layouts:

| Source | Required contents |
|---|---|
| Apple's sample layout | `HardwareModel`, `MachineIdentifier`, `AuxiliaryStorage` and `Disk.img` in one folder |
| A supported bundle | A `config.plist` that specifies the Apple backend |

Other layouts aren't read. Your Mac must support the machine's original hardware model; OSMates checks before copying anything.

1. Resume the machine in its original app if needed, then shut it down. Merge any disk snapshot layers there.
2. Open its folder through File > Open…, or check and import it from Terminal:

   ```sh
   osmates vm import --check ~/Machines/VM.bundle
   printf '%s\n' "$PASSWORD" | osmates vm import ~/Machines/VM.bundle --password-stdin --user alex
   ```

3. Start it in OSMates and sign in.
4. Open My Shared Files and install OSMates Agent.pkg. For macOS 12, copy the package as described in [Install an older macOS](#install-an-older-macos).

The password is optional and is used by `osmates vm sign-in`. ASIF disks convert during import; their size appears afterwards.

An imported machine keeps its identifier. Don't run another copy at the same time, including in the original app. The second copy to start gets a new identity and asks for iCloud sign-in again. `--new-identity` deliberately assigns a new identifier and also requires Apple Account sign-in again.

## Run two macOS machines at once

Apple's limit counts macOS machines running in every app on your Mac. A third start is refused before anything is saved or launched, with the names of the running machines.

Choose Wait to Start, or queue it from Terminal:

```sh
osmates vm start mac3 --queue
```

The machine shows Waiting to Start. Cancel Start or `osmates vm stop mac3` removes it from the queue. When a running machine stops, the first waiting machine starts. A stopped machine with an open window doesn't count.

Starts and runs requested by agents wait automatically, as does installation during creation. If another app is using the available places, OSMates explains this instead of waiting for that app.

## Change the display

The display starts at 2880 × 1800 pixels at 200%, in a window of 1440 × 900 points. A Retina screen shows it pixel for pixel.

Resize the window to request a display suited to its screen. A command-line resize keeps the display's density:

```sh
osmates vm resize mac 1600x1000
```

## Sign in

macOS doesn't report whether the screen is locked. When you see the lock screen, add `--locked`:

```sh
osmates vm sign-in mac --locked
```

## Let agents read the controls

1. In the machine, open System Settings > Privacy & Security.
2. Open Device Control and Data Access, called Accessibility before macOS 27.
3. Allow OSMates Agent. You can also answer the request when macOS first shows it.

The guest agent can then read controls for `osmates vm elements` and the `screen_elements` MCP tool. Clones keep your answer. An agent leaves this decision to you.

## Hear and record sound

Playback uses your Mac's default output. Recording uses its default input when you allow it.

1. Shut the machine down.
2. Use the window's Sound button, I/O > Sound or Machine Settings… > Sound to change mute or microphone settings.
3. Start the machine again to apply them.

From Terminal:

```sh
osmates vm set mac --no-mute
osmates vm set mac --microphone
```

A running machine keeps the sound settings it started with. Turning its microphone off doesn't stop recording until shutdown; Pause pauses the guest. A suspended machine resumes with its previous sound settings. `osmates vm info mac` shows both the saved settings and this run's playback and recording.

The microphone starts off on every new machine and clone, so the guest records silence. With it on, macOS asks for microphone access when the next start first opens the input. Change your answer on your Mac in System Settings > Privacy & Security > Microphone.

If your Mac has no input, the guest records silence and `vm info` reports the microphone as unavailable. OSMates doesn't show playback levels or select a different device.

An agent can't drive a machine whose current run hears your microphone, including one suspended from that run. Turn the microphone off and restart. To start a suspended machine from disk, discarding its saved memory:

```sh
osmates vm stop mac --discard
osmates vm start mac
```

A run started during an agent's control session records silence even after that session ends. Machines created or cloned by agents, including temporary runs, start muted.

## Use a disc

A disc appears under `/Volumes` with its label, as a USB disk.

1. Copy the disc image onto your Mac's own disk if it's on an external volume.
2. Insert it in OSMates.
3. When finished, eject it in the guest's Finder, then choose Eject in OSMates.

Ejecting only in OSMates makes macOS report an improperly ejected disk. After resume or snapshot revert, macOS mounts the disc again.

## Use iCloud

Sign in to your Apple Account yourself inside the machine. OSMates never does this for you and tells agents to leave it to you.

iCloud works in machines installed from macOS 15 or later. Eligibility depends on the original restore image and the Mac running it. Updating macOS inside the machine doesn't change that.

- A clone gets a new identifier and may ask for your Apple Account again. `vm clone` explains this.
- A machine copied to another Mac, manually or through Migration Assistant, gets a new identity and asks you to sign in again.
- A machine [moved to a drive you can unplug](volumes.md#move-a-macos-machine-to-an-external-drive) gets a new identity if it starts on another Mac, and asks you to sign in again there.
- If two copies run together, the second gets a new identity and asks you to sign in again.

A machine starts only on a Mac that supports its original hardware model. If yours doesn't, OSMates stops before launch and names both macOS versions when they differ. Update this Mac, return to the original Mac or create a new machine.

See Apple's [Using iCloud with macOS virtual machines](https://developer.apple.com/documentation/virtualization/using-icloud-with-macos-virtual-machines) and [iCloud User Guide](https://support.apple.com/guide/icloud/welcome/icloud).

## Update macOS inside a machine

OSMates saves the machine before it installs a macOS update. Some updates leave a machine at a black screen, so you need a way back. See [known issues](known-issues.md#recover-a-macos-machine-after-an-update).

1. Start the machine.
2. Select it in the library and choose Machine > Update macOS…. You can also Control-click it.
3. Check the update OSMates shows, then click Update.
4. If OSMates asks, enter the password of the machine's account.

OSMates first saves the machine as a snapshot named `Before macOS <version>`. If it can't, nothing is installed and the sheet says why. macOS then installs the update and restarts the machine. This can take 30 minutes or more. You can close the sheet; the update goes on.

From Terminal, give OSMates the password once, then update:

```sh
osmates vm password <machine>
osmates vm update-macos <machine>
```

When the machine is back, the command names the new version and the snapshot to revert to. To see what Software Update offers without changing anything, add `--list`.

### Updates you start in the machine

While Software Update offers an update that restarts the machine, OSMates saves the running machine. It saves every 6 hours on the update's first day, then once a day. These snapshots are also named `Before macOS <version>`, and Keep in Machine Settings… > Snapshots counts them.

If a save fails, for example when the disk is full, you get a notification. OSMates tries again in 30 minutes.

An update you install within minutes of its offer can come before the first snapshot. Update with Update macOS… to be sure.

### Go back after an update

Revert to the `Before macOS <version>` snapshot. See [Save and restore a machine](snapshots.md#take-and-revert-snapshots).

`osmates vm info <machine>` names the snapshot that goes back to the older version. Keep doesn't delete it until macOS changes again.

After the revert, Software Update can install the same update again. To stay on the older version, turn off automatic updates in the machine's System Settings.

### Upgrade to a new major version

Update macOS… installs updates of the machine's own major version only. Install an upgrade from System Settings in the machine. OSMates saves the machine while the upgrade is offered.

To get a newer macOS without updating inside a machine, create a new machine from that version's restore image. OSMates doesn't install a restore image over an existing machine.

See [Apple's limits](not-yet.md#check-apples-limits) for other restrictions on macOS machines.
