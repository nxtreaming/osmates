# Save and restore a machine

Take a snapshot before changing a machine, then revert if you need to. You can also make a clone, suspend your work or run a command in a temporary copy.

## Take and revert snapshots

1. Select the machine and choose Machine > Take Snapshot….
2. Enter a name. Select Include Memory to save the running machine as it is, then click Take Snapshot.
3. When you need to go back, open View > Snapshots (⌘2), select the snapshot and choose Revert….
4. Read the confirmation. It explains what you'll lose and what OSMates saves first.

From Terminal:

```sh
osmates snapshot create dev --name clean --memory
osmates snapshot list dev
osmates snapshot revert dev clean
```

Taking a snapshot briefly pauses a running machine, then lets it continue. A fragmented disk takes longer. Saving memory adds about half a second per GiB in use.

A snapshot with memory resumes where the machine was. It also restores its CPU count, memory, display and Windows processor name. A stopped machine's snapshot contains only disks. Temporary machines can't take snapshots.

Reverting discards changes since the snapshot. OSMates saves the current machine first unless its snapshot policy says otherwise. It then turns a running machine off without a shutdown. Unfinished writes to shared folders are lost. If the machine is already shutting down, OSMates waits for it.

A Windows snapshot with memory needs free space equal to the machine's memory plus 1 GiB. Windows gets a new VM Generation ID after every revert and in a clone.

A Linux machine with [3D acceleration](linux.md#use-3d-acceleration) on can't save memory. Turn it off and restart the machine first.

A Linux machine with a display, or one started with a disc, needs its guest's USB controller driver to save memory. The supplied images include it. Without that driver, `snapshot create --memory` fails without saving anything. Automatic snapshots save only disks. See [Save memory in a Linux machine with a display](known-issues.md#save-memory-in-a-linux-machine-with-a-display) to add the driver.

## Use the Snapshots view

1. Select a machine in the library.
2. Choose View > Snapshots (⌘2). From a machine's window, choose Machine > Show Snapshots.
3. Select a snapshot to see its screen, file size, space freed by deletion and the effect of a revert in the inspector.

Snapshots appear newest first. Click a column heading to sort by Name, Created, Contents, Origin, Size or Keep. Contents shows Memory and disk, Disk or Disk, as after a power cut. The last means the guest agent couldn't write cached data to disk first. A snapshot being saved appears first as Saving.

Use Take Snapshot… in the toolbar or Machine menu to save another snapshot. Automatic Snapshots… opens the machine's Snapshots settings.

Press Space for Quick Look or ⌘C to copy a snapshot's name. Control-click for Revert…, Rename…, Keep or Don't Keep, Quick Look and Delete….

File sizes count blocks shared with the machine's disk, as Finder and `du` do. Deleting a snapshot usually frees less than its listed size. `osmates snapshot list dev` reports disk size, file size and space freed by deletion in GiB.

### Undo an agent's session

Use [Undo Agent Session…](agents.md#undo-an-agents-changes) to restore the disks from the start of a session. That guide explains what the undo leaves unchanged.

## Keep, rename and delete snapshots

- To keep a snapshot, select Keep in its row or inspector. OSMates won't delete it automatically.
- To rename it, press Return, double-click it or choose Rename…. Names must be unique within the machine.
- To delete it, press Delete or choose Delete…, then confirm. ⌘⌫ doesn't delete a machine from this view.

From Terminal:

```sh
osmates snapshot edit dev clean --name fresh --keep
osmates snapshot delete dev fresh
```

## Schedule automatic snapshots

1. Open Machine Settings… > Snapshots.
2. Set While Running to Every Hour or Every Day. Choose Never to stop scheduled snapshots.
3. Choose whether to Include Memory and how many snapshots to Keep.
4. Leave Before Reverting on to save the current machine before going back.

From Terminal:

```sh
osmates snapshot auto dev --every daily --memory
```

Without options, `snapshot auto` shows the policy. With options, it changes only those settings. Lowering Keep asks first because it deletes snapshots beyond the new limit.

By default, OSMates saves the disk before each revert. It always saves one before the first start on a new OSMates version, before [installing Windows drivers](windows.md#get-new-drivers) and before [a macOS update](macos.md#update-macos-inside-a-machine). It keeps the last five of each. Every agent session starts with a snapshot too; OSMates keeps the last three of those.

Snapshots agents take with `vm_snapshot` or `osmates agent` show Agent as their origin. Keep counts them together, whichever agent took them, so OSMates deletes the oldest beyond the limit. Each one needs room for the machine's current disk data, plus memory when requested, beyond the 6 GiB required to start. Snapshots you take in the app or Terminal are never deleted automatically.

## Recover after an OSMates update

Look for `Before OSMates <version>` in the Snapshots view. OSMates saves it before a machine first starts on a new version.

This applies to starts from the app, Terminal, `vm_start` and the update itself. For a machine suspended across the update, the snapshot contains disks as they were suspended. It includes memory only if the snapshot policy includes it.

If OSMates can't save the snapshot, the machine doesn't start. The error explains why, and the next start tries again. Keep controls these snapshots, with five retained by default. Temporary machines and `osmates run` clones don't get them.

To return to the earlier app and machine together, follow the steps below.

## Go back to an earlier version

1. Read Changed in the release notes for the version you're leaving. It says if machines it started can no longer open in older versions.
2. In Settings > Updates, turn off Download and install updates automatically. Otherwise the older app downloads the newer version and installs it when you quit.
3. Download the earlier version. Each release's notes link the previous release, and old release links remain available. During the beta, sign in at [osmates.com/beta](https://osmates.com/beta).
4. Replace OSMates in Applications and open it. Follow [Finish an update with machines running](install.md#finish-an-update-with-machines-running) if needed.
5. Revert each machine to `Before OSMates <newer version>`, then start it.
6. When offered the newer version again, choose Skip This Version.

Replace the app before reverting. Otherwise the next start runs the reverted machine on the newer version again.

## Let programs in a machine save and restore it

1. Open Machine Settings… > Agents.
2. Turn on Programs in This Machine May Ask for Snapshots, Reverts and Restarts. It starts off.
3. Run `osmates-agent host` inside the machine as root or an administrator.

You can grant or revoke this access from Terminal on your Mac:

```sh
osmates agents allow guest --vm dev --scope snapshots --for always
osmates agents revoke guest --vm dev
```

| System | Command and location |
|---|---|
| Linux | `sudo osmates-agent host ...`; installed at `/usr/local/bin/osmates-agent` |
| macOS | `sudo osmates-agent host ...`, or run as an administrator; installed at `/usr/local/bin/osmates-agent` |
| Windows | `osmates-agent host ...` in a command prompt; installed at `C:\Program Files\OSMates\osmates-agent.exe` |

For example, inside a Linux machine:

```sh
sudo osmates-agent host snapshot --name before-tests
sudo osmates-agent host list
sudo osmates-agent host revert before-tests
sudo osmates-agent host restart
sudo osmates-agent host status --json
```

`snapshot` saves disks. Add `--memory` to save the running state too. Without `--name`, OSMates uses `Asked by <account>, <date and time>`.

`revert` accepts the name or ID of a snapshot requested from inside the machine. Programs there can't list or revert your snapshots or your agents' snapshots. OSMates saves the current state according to the snapshot policy, answers the command, then turns the machine off and starts it again.

`restart` waits for the guest to shut down, however long that takes, then starts it cold with the same window and network. Windows may install updates during shutdown. A separate start, stop, suspend, revert or delete cancels that automatic start.

`status` reports whether requests are allowed, the last revert by anyone and the last restart requested from inside the machine. With the setting off, it reports only the last revert. `--json` returns one object.

### Check the result of a guest request

| Exit code | Meaning |
|---|---|
| `0` | Done |
| `1` | Refused, with a reason |
| `3` | The machine was reverted while the command waited |
| `64` | Invalid command |
| `69` | The guest agent or OSMates didn't answer |

A program waiting in `snapshot --memory` returns exit code 3 and the snapshot name when you later revert to that snapshot.

`vm exec` and `vm_exec` report the exit of a `revert` or `restart` command. After answering it, OSMates waits up to 10 seconds for programs being followed from your Mac to finish before turning the machine off.

Each snapshot needs room for the current disk data, plus memory when requested, beyond the 6 GiB required to start. If there isn't enough room, the command reports the available space.

Requests run one at a time, up to 10 per minute. Revert and restart are refused during an agent session or an OSMates update. Snapshots requested inside the machine and saves before their reverts each use the Keep limit, separately from your snapshots.

These requests never open a question or notification on your Mac. Find them in the library's Activity with From set to Everyone.

On Windows, use the full path until the next sign-in if your session began before the guest agent was installed or updated. On macOS, programs started by launchd may not have `/usr/local/bin` on PATH.

## Clone a machine

Run this in Terminal to make a clone that deletes itself when it stops:

```sh
osmates vm clone dev scratch --ephemeral
```

Leave out `--ephemeral` to keep it. Add `--snapshot` to clone a snapshot instead of the current machine. To make many machines from one state that stays as it is, use a [template](templates.md).

A clone gets its own name, identity, MAC address and SMBIOS UUID. APFS shares disk blocks until they change. Cloning a running machine captures its current state and leaves it running.

Clones keep shared folders and the clipboard setting, but no forwarded ports. A Linux clone doesn't run its source's user-data again. A macOS clone may ask you to sign in to your Apple Account again for [iCloud](macos.md#use-icloud).

## Run one command in a temporary clone

```sh
osmates run dev --copy-in src:/srv/src -- make -C /srv/src test
```

`osmates run` clones and starts the machine, copies `--copy-in` files, runs the command and collects `--copy-out` files. It deletes the clone even if the command fails and returns the command's exit code. The source machine stays unchanged.

Leave out the machine to run the command in a clone of the [template for agents](templates.md#the-template-for-agents):

```sh
osmates run -- uname -a
```

These clones have no shared folders or forwarded ports. Files copied out are [quarantined](files.md#open-files-copied-from-a-guest), like downloads.

## Compact a fragmented disk

1. Shut down the machine.
2. Choose Compact Disk… in the Overview's Storage section or the library's Machine menu.
3. Follow progress in the Overview. Choose Cancel to stop.

From Terminal:

```sh
osmates vm compact dev
```

Compacting rewrites the disk into fewer pieces. It needs room for the current disk data. If less than 20 GiB would remain, the disk may stay fragmented. The app and command warn before starting.

Snapshots and clones can take longer on fragmented disks. For a running machine, APFS must give the copied disk its own data while the machine pauses. This can take a few seconds, or around 20 seconds for a Windows disk used for months, depending on disk activity.

The window says Taking Snapshot. Windows' clock stops during the pause. For a stopped machine, that work happens when the copy or source next starts. Deleting a copy returns at once; APFS frees blocks in the background.

The Overview and `osmates vm info` report fragmentation. A long pause can still stall a busy Windows machine. See [known issues](known-issues.md#prevent-windows-disk-stalls-around-snapshots).

## Suspend a machine

Choose Suspend in the Machine menu, library or Dock menu. It saves memory and device state in the machine's bundle, then turns the machine off. You need free space equal to its memory plus 1 GiB.

Choose Resume to return to your work, even after restarting your Mac. From Terminal:

```sh
osmates vm suspend dev
osmates vm start dev
```

`osmates vm stop dev --discard` discards saved memory instead. Suspend in the [quit dialog](app.md#quit-a-machine) does the same as the menu command.

Suspending isn't available for:

- temporary machines, which end when they stop;
- machines still starting;
- machines paused by OSMates, such as when the volume is nearly full;
- Linux machines with a display or disc whose guest lacks the USB controller driver;
- Linux machines with [3D acceleration](linux.md#use-3d-acceleration) on.

`vm suspend` explains why and leaves the machine running. Quitting asks whether to shut down instead; logging out shuts it down.

## Pause a machine

See [Shut down, pause or suspend a machine](app.md#shut-down-pause-or-suspend-a-machine) for Pause and Resume in the app and Terminal.
