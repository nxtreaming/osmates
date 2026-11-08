# Snapshots, clones and suspend

Take a snapshot before your agent edits the registry. If it breaks Windows, revert. Or run one command in a throwaway clone and get its exit code back.

## Take and revert snapshots

```sh
osmates snapshot create dev --name clean --memory
osmates snapshot list dev
osmates snapshot revert dev clean
```

- A running machine keeps running. It pauses for a fraction of a second, longer for a disk in many pieces.
- `--memory` saves the memory too, so a revert resumes the machine where it was. That adds about half a second per GiB in use.
- A revert to a snapshot with memory brings back the processors, memory, display and Windows processor name it was taken with.
- A revert saves the machine as it is first, unless its policy says not to.
- Then a running machine is turned off without shutting down, so writes to shared folders it hadn't finished are lost. A machine that's already shutting down is waited for.
- What the machine wrote since the snapshot is lost.

A Windows snapshot with memory needs room for the machine's memory and 1 GiB more. Windows sees a new VM Generation ID after every revert, and in a clone.

A Linux machine with a display saves its memory only while its guest drives the USB controller of its keyboard and pointer. The library's images do. Otherwise `snapshot create --memory` says why and saves nothing. A snapshot OSMates takes by itself keeps the disks only.

## Use the Snapshots view

Select a machine in the library and choose View > Snapshots (⌘2), or Show Snapshots in its window's Machine menu. The table lists its snapshots, newest first, with their Name, when they were Created, their Contents, their Origin, their Size and Keep. Contents says Memory and disk, Disk, or "Disk, as after a power cut" when the guest agent couldn't write the machine's cached data out first. Click a column's title to sort by it. The inspector shows the snapshot's screen, what its files take, what deleting it frees and what a revert does. It also has Keep, a switch that does what the column's checkbox does.

- Take Snapshot…, in the toolbar, the library's Machine menu or the machine's window, asks for a name and whether to include memory. A shut-down machine's snapshot holds its disks only. A temporary machine takes none. A snapshot on its way shows first, as Saving.
- Revert… puts the machine back. The alert says what's lost and what's saved first.
- Return, a double-click or Rename… renames the snapshot. A name another snapshot of the machine has is refused.
- Keep keeps a snapshot from automatic deletion.
- Space shows its screen in Quick Look, and ⌘C copies its name.
- The Delete key, or Delete…, deletes it after asking. ⌘⌫ deletes no machine here.
- Automatic Snapshots… opens the Snapshots pane of the machine's settings.

Control-click a snapshot for Revert…, Rename…, Keep or Don't Keep, Quick Look and Delete….

A snapshot's files count the blocks it shares with the machine's disk, as Finder and `du` do, so deleting it frees less than that. `snapshot list` gives each snapshot's disk size, what its files take and what deleting it frees, in GiB.

After an agent's session, Undo Agent Session…, in the Machine menu or the Overview's Agent section, takes back everything since the session's snapshot, in one step. The machine as it was is kept too. If another session's snapshot became the latest while it asked, nothing changes, and it asks again about that one.

## Keep, rename and delete snapshots

```sh
osmates snapshot edit dev clean --name fresh --keep
osmates snapshot delete dev fresh
```

A kept snapshot is never deleted automatically.

## Take snapshots by themselves

OSMates snapshots a machine's disk before each revert by default, always before its first start on a new version of OSMates, and before it installs new Windows drivers in a Windows machine ([Get new drivers](windows.md#get-new-drivers)), and keeps the last 5 of each. Add hourly or daily ones:

```sh
osmates snapshot auto dev --every daily --memory
```

Without options, `snapshot auto` prints the policy, and with some it changes only those. The Snapshots pane of Machine Settings… changes the same things: Before Reverting, While Running, Include Memory and Keep. Lowering Keep asks first, since it deletes the snapshots past the new number. An agent's session always begins with a snapshot, and the last 3 of those are kept.

## After an OSMates update

The first time a new version of OSMates starts a machine, it saves the machine's disk first, as the snapshot `Before OSMates <version>`. If the new version breaks the machine, revert to it.

- Every start counts: `vm start`, Start in the app, an agent's `vm_start`, and the machines an update brings back.
- For a machine suspended across the update, the snapshot holds its disks as the suspend left them. It holds the memory too only when the machine's policy includes memory.
- If the snapshot can't be taken, the machine doesn't start, and the error says why. The next start tries again.
- These snapshots are kept like other automatic ones: the last 5 by default, set by Keep.
- Temporary machines and the clones `osmates run` makes don't get one.

## Go back to an earlier version

1. Read the Changed section of the notes of the version you're leaving. It says when machines that version started no longer open in earlier versions.
2. In Settings > Updates, turn off Download and install updates automatically. Otherwise the earlier version downloads the newer one again and installs it when it quits.
3. Download the earlier version. Each release's notes link the one before it, and every release stays at its link. During the private beta, the link opens once you're signed in at [osmates.com/beta](https://osmates.com/beta).
4. Drag the earlier OSMates over the one in Applications, and open it. It finishes as an update does, also while machines run: see [When machines run](install.md#when-machines-run).
5. Revert each machine to `Before OSMates <newer version>`, and start it.
6. When OSMates offers the newer version again, choose Skip This Version.

Go back before you revert: after a revert under the newer version, the machine's next start runs it on that version again.

## From inside the machine

A program in a machine, such as a coding agent that runs there, can take a snapshot of that machine, revert it to one of its own snapshots, or restart it. It's off until you turn it on for the machine: in its Settings window, Agents pane, turn on Programs in This Machine May Ask for Snapshots, Reverts and Restarts, or from Terminal:

```sh
osmates agents allow guest --vm dev --scope snapshots --for always
osmates agents revoke guest --vm dev
```

Then root and the machine's administrators run `osmates-agent host` in it:

| | Linux | macOS | Windows |
|---|---|---|---|
| Command | `sudo osmates-agent host ...` | `sudo osmates-agent host ...`, or as an administrator | `osmates-agent host ...` in a command prompt |
| Full path | `/usr/local/bin/osmates-agent` | `/usr/local/bin/osmates-agent` | `C:\Program Files\OSMates\osmates-agent.exe` |

```sh
sudo osmates-agent host snapshot --name before-tests
sudo osmates-agent host list
sudo osmates-agent host revert before-tests
sudo osmates-agent host restart
sudo osmates-agent host status --json
```

- `snapshot` saves the disk; with `--memory` it saves the running machine as it is. Without `--name`, the snapshot is called `Asked by <account>, <date and time>`.
- `revert` goes back to a snapshot that programs in the machine took, by its name or id. It saves the machine first as its snapshot policy says, answers, then turns the machine off and starts it again. Your snapshots and your agents' stay yours: programs in the machine neither list nor revert to them.
- `restart` shuts the guest down and starts it cold, with the window and network it ran with. It waits for the guest's shutdown however long it takes, as Windows may install updates then. If you start, stop, suspend, revert or delete the machine meanwhile, it doesn't start by itself.
- `vm exec`, or an agent's `vm_exec`, that ran `revert` or `restart` reports the command's exit. Once the command has its answer, OSMates waits up to 10 seconds for the programs followed from your Mac to end before the machine goes.
- `status` says whether programs may ask, the machine's last revert, by anyone, and the last restart a program asked for. With the switch off it says only when the machine was reverted.
- Exit codes: 0 done, 1 refused with the reason, 3 the machine was reverted while the command waited, 64 a mistake in the command, 69 the guest agent or OSMates did not answer. `--json` prints one object.
- A program that waits in `snapshot --memory` comes back with exit 3 and the snapshot's name when you revert to that snapshot later.
- A snapshot a program asks for needs room on your Mac for the machine's disk as it is now, and its memory with `--memory`, beside the 6 GiB that starts need. Without it, the command says how much there is.
- Programs in a machine get 10 requests a minute, one at a time. A revert or restart is refused while an agent's session holds the machine, and while OSMates updates.
- Their snapshots and the saves before their reverts are kept like automatic ones, Keep of each, apart from yours.
- On Windows, programs started in a session that was signed in before the agent was installed or updated find `osmates-agent` at the next sign-in; use the full path meanwhile. On macOS, programs launchd starts may not have `/usr/local/bin` on their path.
- Programs in the machine never make OSMates ask you anything, and you get no notification. The library's Activity lists what they did while From is Everyone.

## Clone a machine

```sh
osmates vm clone dev scratch --ephemeral
```

- A clone gets its own name, identity, MAC address and SMBIOS UUID.
- Cloning doesn't copy the disk.
- A running machine is cloned as it is now, and keeps running.
- `--ephemeral` deletes the clone once it stops. `--snapshot` clones a snapshot instead.
- A clone keeps its source's shares and clipboard setting, but none of its forwarded ports.
- A Linux clone doesn't run its source's user-data again.
- iCloud in a clone of a macOS machine may ask for your Apple Account again: see [Use iCloud](macos.md#use-icloud).

## Run one command in a throwaway clone

```sh
osmates run dev --copy-in src:/srv/src -- make -C /srv/src test
```

`osmates run` clones the machine and starts the clone. It copies `--copy-in` files in, runs the program and copies `--copy-out` files out. Then it deletes the clone, whatever happened. It exits with the program's status, and the source machine doesn't change.

What `--copy-out` brings to your Mac is [quarantined](files.md#files-from-a-guest-are-quarantined), as a download is.

A clone that `osmates run` makes gets no shared folders and no forwarded ports.

## Keep the disk in few pieces

A snapshot, a clone or `osmates run` of a running machine holds it while APFS gives the copy of its disk data of its own. That takes longer the more pieces the disk image is in, and the busier your Mac is. It's a few seconds, up to about 20 for a Windows disk used for months.

- A Windows guest doesn't notice the hold, since its clock stands still. The window says Taking Snapshot.
- A copy of a stopped machine takes that time when it, or its source, next starts.
- Deletes return at once, and APFS frees the blocks in the background.

`osmates vm info` and the Overview's Storage section say when a disk is in many pieces. `osmates vm compact`, or Compact Disk… in the Overview or the Machine menu, rewrites a stopped machine's disk in fewer, with its progress and Cancel in the Overview. It needs room for the disk's data while it works. With less than 20 GiB left after the copy, the disk may stay in many pieces, and both say so before they start.

```sh
osmates vm compact dev
```

A long hold can still stall a busy Windows machine: see [known issues](known-issues.md#a-busy-windows-disk-can-stall-after-a-snapshot-or-clone).

## Suspend a machine

```sh
osmates vm suspend dev
osmates vm start dev
```

`vm suspend` saves the machine's memory and devices to its bundle and turns it off. It needs the machine's memory and 1 GiB more free on your Mac. `vm start` resumes the machine where it was, even after your Mac restarts. `vm stop --discard` throws the saved memory away instead. In the app, Suspend in the Machine menu, the library or the Dock menu does the same, and so does Suspend when you [quit a machine](app.md#quit-a-machine).

These machines can't be suspended:

- an ephemeral machine, which ends when it stops;
- a machine that's still starting;
- a machine OSMates holds paused, as when your Mac's volume is nearly full;
- a Linux machine with a display whose guest has no driver for the USB controller of its keyboard and pointer.

`vm suspend` says why. Quitting such a machine can only shut it down, and logging out of your Mac does the same.

## Pause a machine

`osmates vm pause` holds a running machine's guest, with its clock standing still. Meanwhile the guest takes no input, commands or files. `osmates vm resume` lets it run on.
