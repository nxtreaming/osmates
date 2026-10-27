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
- A revert to a snapshot with memory brings back the processors, memory and display it was taken with.
- A revert saves the machine as it is first, unless its policy says not to.
- Then a running machine is turned off without shutting down, so writes to shared folders it hadn't finished are lost. A machine that's already shutting down is waited for.
- What the machine wrote since the snapshot is lost.

A Windows snapshot with memory needs room for the machine's memory and 1 GiB more. Windows sees a new VM Generation ID after every revert, and in a clone.

A Linux machine with a display saves its memory only while its guest drives the USB controller of its keyboard and pointer. The library's images do. Otherwise `snapshot create --memory` says why and saves nothing. A snapshot OSMates takes by itself keeps the disks only.

## Use the Snapshots window

Machine > Show Snapshots lists a machine's snapshots, newest first. Each shows the screen when it was taken, what it holds, why it was taken and what deleting it frees. Its commands are Take Snapshot…, Revert…, Rename, Keep, Quick Look (Space) and Delete….

After an agent's session, Undo Session… there takes back everything since the session's snapshot, in one step. The machine as it was is kept too.

## Keep, rename and delete snapshots

```sh
osmates snapshot edit dev clean --name fresh --keep
osmates snapshot delete dev fresh
```

A kept snapshot is never deleted automatically.

## Take snapshots by themselves

By default, OSMates snapshots a machine's disk before each revert, and keeps the last 5. Add hourly or daily ones:

```sh
osmates snapshot auto dev --every daily --memory
```

Without options, `snapshot auto` prints the policy. The Snapshots pane of Machine Settings… changes the same things. An agent's session always begins with a snapshot, and the last 3 of those are kept.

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

## Run one command in a throwaway clone

```sh
osmates run dev --copy-in src:/srv/src -- make -C /srv/src test
```

`osmates run` clones the machine and starts the clone. It copies `--copy-in` files in, runs the program and copies `--copy-out` files out. Then it deletes the clone, whatever happened. It exits with the program's status, and the source machine doesn't change.

A clone that `osmates run` makes gets no shared folders and no forwarded ports.

## Keep the disk in few pieces

A snapshot, a clone or `osmates run` of a running machine holds it while APFS gives the copy of its disk data of its own. That takes longer the more pieces the disk image is in, and the busier your Mac is. It's a few seconds, up to about 20 for a Windows disk used for months.

- A Windows guest doesn't notice the hold, since its clock stands still. The window says Taking Snapshot.
- A copy of a stopped machine takes that time when it, or its source, next starts.
- Deletes return at once, and APFS frees the blocks in the background.

`osmates vm info` says when a disk is in many pieces. `osmates vm compact`, or Compact Disk… in the library, rewrites a stopped machine's disk in fewer. It needs room for the disk's data while it works. With less than 20 GiB left after the copy, the disk may stay in many pieces, and both say so before they start.

```sh
osmates vm compact dev
```

A long hold can still stall a busy Windows machine: see [known issues](known-issues.md#a-busy-windows-disk-can-stall-after-a-snapshot-or-clone).

## Suspend a machine

```sh
osmates vm suspend dev
osmates vm start dev
```

`vm suspend` saves the machine's memory and devices to its bundle and turns it off. It needs the machine's memory and 1 GiB more free on your Mac. `vm start` resumes the machine where it was, even after your Mac restarts. `vm stop --discard` throws the saved memory away instead. In the app, Machine > Suspend does the same, and so does Suspend when you [quit a machine](app.md#quit-a-machine).

These machines can't be suspended:

- an ephemeral machine, which ends when it stops;
- a Linux machine with a display whose guest has no driver for the USB controller of its keyboard and pointer.

`vm suspend` says why. Quitting such a machine can only shut it down, and logging out of your Mac does the same.

## Pause a machine

`osmates vm pause` holds a running machine's guest, with its clock standing still. Meanwhile the guest takes no input, commands or files. `osmates vm resume` lets it run on.
