# Install and use macOS

Install macOS from Apple's restore image and run up to two macOS machines at a time.

## Install macOS

1. Choose **File > New Machine…**, select **macOS from Apple** and click **Continue**.
2. Enter a name, then a **Password** and **Verify** for the account.
3. Check **Language & Region** and the resources.
4. Click **Create**. The app downloads the newest restore image your Mac supports.
5. Start the machine when creation finishes.

For macOS 27 and later, creation boots the machine once to set up your account and install the guest agent. It ends with the machine stopped. The account signs in by itself at each start.

In Terminal:

```sh
printf '%s\n' "$PASSWORD" | osmates vm create mac --image macos --password-stdin
osmates vm start mac
```

macOS 27 and later require `--password-stdin`. Add `--ipsw <file>` to use a restore image you already have. Remote Login stays off unless you add `--remote-login`.

To move an existing machine, see [Move a machine from another app](import-machine.md#move-macos-from-another-app).

## Choose language, region, time zone and keyboard

For macOS 27 and later, the form starts with your Mac's languages, region, time zone and keyboard layouts. Change them under **Language & Region**. Older restore images ask in Setup Assistant instead.

In Terminal:

```sh
printf '%s\n' "$PASSWORD" | osmates vm create mac --image macos --password-stdin \
    --language en-US,en-GB --region GB --time-zone Europe/London --keyboard Dvorak
```

`--keyboard` takes up to eight Apple layout IDs, such as `Dvorak` or `com.apple.keylayout.French`. The first is selected. Machines that agents create use U.S.

Add input methods and other layouts in the machine's System Settings. `osmates vm info mac` shows your choices and the machine's current settings. For typing, see [Type with another keyboard layout](window.md#type-with-another-keyboard-layout).

## Install an older macOS

1. In New Machine, select **macOS from an IPSW File…** and click **Continue**.
2. Choose the older restore image and click **Create**.
3. Start the machine and finish Setup Assistant.
4. In the guest, open `/Volumes/My Shared Files` and install `OSMates Agent.pkg`.

After that, `vm exec` and `vm copy` work. The shared folder disappears at the next start once the agent answers.

macOS 12 doesn't mount the share. Copy `OSMates Agent.pkg` from `OSMates.app/Contents/Resources/MacGuestTools` into the guest, for example with AirDrop, then install it.

## Run two macOS machines at once

Apple allows two macOS machines at a time, counting every app on your Mac. A third start is refused and names the running machines. [OSMates Free](editions.md) also runs two machines of any system at once.

Click **Wait to Start**, or in Terminal:

```sh
osmates vm start mac3 --queue
```

The machine shows **Waiting to Start**. When a running machine stops, the first waiting one starts. Click **Cancel Start**, or run `osmates vm stop mac3`, to leave the queue. A stopped machine with an open window doesn't count.

Starts that agents request wait on their own. If another app holds the places, OSMates says so instead of waiting.

## Sign in

macOS doesn't report a locked screen. When you see the lock screen, run:

```sh
osmates vm sign-in mac --locked
```

## Let agents read the controls

1. In the machine, open **System Settings > Privacy & Security**.
2. Open **Device Control and Data Access**. Before macOS 27 it's called **Accessibility**.
3. Allow **OSMates Agent**.

Or answer the request when macOS first shows it. Then `osmates vm elements` and the `screen_elements` tool can read controls. Clones keep your answer. Agents leave this to you.

A machine whose run hears your microphone can't be driven by an agent. See [Hear and record sound](settings.md#hear-and-record-sound).

## Use iCloud

Sign in to your Apple Account yourself, inside the machine. OSMates never does it, and agents leave it to you.

iCloud works in machines installed from macOS 15 or later. Updating macOS inside the machine doesn't change that.

You'll sign in again when the machine gets a new identity:

- You clone it.
- You copy it to another Mac, by hand or with Migration Assistant.
- You [move it to a drive you can unplug](volumes.md#move-a-machine) and start it on another Mac.
- Two copies run together. The second one gets the new identity.

A clone that [keeps the machine identifier](clone.md#keep-a-macos-machines-identifier) is a copy. OSMates doesn't start it while another copy runs.

A machine starts only on a Mac that supports its original hardware model. Otherwise OSMates stops before launch and names both macOS versions. Update this Mac, return to the original Mac or create a new machine.

See Apple's [Using iCloud with macOS virtual machines](https://developer.apple.com/documentation/virtualization/using-icloud-with-macos-virtual-machines).

## Run programs on the desktop

`osmates vm exec <machine> --desktop -- <program>` runs a program as the user signed in at the screen. It works like `--desktop` on Windows. `--arch` isn't available on macOS.

## Update macOS inside a machine

OSMates saves the machine before it installs an update. Some updates leave a black screen, so you need a way back. See [macOS machine breaks after an update](known-issues.md#macos-machine-breaks-after-an-update).

1. Start the machine.
2. Select it in the library and choose **Machine > Update macOS…**.
3. Check the update, then click **Update**.
4. If asked, enter the password of the machine's account.

OSMates saves the machine as a snapshot named `Before macOS <version>`. If it can't, nothing is installed and the sheet says why. The install takes 30 minutes or more. You can close the sheet.

In Terminal, give OSMates the password once, then update:

```sh
osmates vm password <machine>
osmates vm update-macos <machine>
```

Add `--list` to see what Software Update offers without installing.

If an update leaves macOS less than half of the machine's memory, the machine window and `osmates vm info` say how much it can use. `osmates vm info` also names the snapshot to revert to.

To go back, revert to the `Before macOS <version>` snapshot. See [Save and restore a machine](snapshots.md#take-and-revert-snapshots). Keep doesn't delete it until macOS changes again. Software Update can offer the same update again, so turn off automatic updates to stay.

### Updates you start in the machine

While Software Update offers an update that restarts the machine, OSMates saves the running machine every 6 hours on the first day, then once a day. These snapshots have the same name. If a save fails, you get a notification and OSMates tries again in 30 minutes.

An update you install within minutes of its offer can come before the first snapshot. Use **Update macOS…** to be sure.

### Upgrade to a new major version

**Update macOS…** installs updates of the machine's own major version. Install an upgrade from System Settings in the machine. OSMates saves the machine while the upgrade is offered. To get a newer macOS without updating inside a machine, create a new machine from its restore image.

For other limits, see [Apple's limits](not-yet.md#apples-limits). To change the display or sound, see [Change settings](settings.md).
