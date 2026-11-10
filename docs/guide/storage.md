# Manage disk space

Grow a machine's disk, keep enough free space on your Mac, see what machines take and back them up.

## Grow a disk

Disks can grow but can't shrink.

1. Shut down the machine.
2. Open **Machine Settings… > Storage**.
3. Click **Grow Disk…**, enter a size and confirm.
4. Start the machine.

At the next start the guest extends its system volume to fill the disk. Linux grows its partition and file system. Windows extends C:. macOS grows its system volume.

In Terminal:

```sh
osmates vm set <machine> --disk 96G
```

**Storage** and `osmates vm info` show growth that is waiting and why. If it fails, click **Try Again at Next Start**. Snapshots keep the size they were taken with.

## Keep room on your Mac

OSMates warns you when the volume holding your machines has less than about 14 GiB free. Finder's figure can be higher because it counts purgeable space. The warning watches your startup disk only.

| Free space | What happens |
|---|---|
| Under 14 GiB | A notification, with a sound. |
| Under 6 GiB | Starts, clones, snapshots and `osmates run` are refused. The error names the volume and how much to free. |
| About 4 GiB on Linux and macOS | The machine pauses and guest requests are refused. |
| Volume full on Windows | The machine pauses and guest requests fail. |

A Linux or macOS machine continues by itself if space returns to about 6 GiB within a few seconds. A Windows machine continues with its programs intact once space returns.

`vm list` and `vm info` show `paused` and the reason. `vm resume` can't override a pause for space. `vm stop` and **Shut Down** still work. If a copy or download fills the volume, click **Resume** after you make room.

To free space on your startup disk, [move machines to another drive](volumes.md#move-a-machine).

Windows gives back deleted space through trim. Your Mac reclaims it once no snapshot or clone uses those blocks. ExFAT and FAT volumes can't reclaim it.

## See what machines take

Open a machine's **Overview** and look at **Storage**.

- **Disk size** is the guest's capacity.
- **Total on This Mac** counts the whole machine, including snapshots, saved memory and firmware.
- **Snapshots** shows their share.

Figures count blocks shared between files, as Finder and `du` do. Deleting a snapshot frees the amount shown in the Snapshots view, not its file size.

**Usage** shows guest CPU, Mac CPU, power and memory against the machine's budget while it runs. A machine over budget for about a minute sends a notification. `osmates vm info` shows the same figures. For a Windows machine, **Usage** also shows the power its process draws when your Mac reports it. `osmates vm info --json` gives it as `activity.watts`.

## Compact a fragmented disk

Snapshots and clones pause a running machine while its disk is copied. A fragmented disk makes the pause longer, up to about 20 seconds for a Windows disk used for months. The window says Taking Snapshot. A busy Windows machine can still stall. See [known issues](known-issues.md#windows-stalls-around-snapshots).

1. Shut down the machine.
2. Choose **Compact Disk…** in the Overview's **Storage** section or the library's **Machine** menu.
3. Watch the progress in the Overview. Click **Cancel** to stop.

In Terminal:

```sh
osmates vm compact <machine>
```

Compacting needs room for the disk's current data. If less than 20 GiB would remain, the disk may stay fragmented, and you're warned first. The Overview and `osmates vm info` report fragmentation.

## Back up machines with Time Machine

Time Machine skips machines by default, because their disks are large and change while they run.

1. Open **Settings > General > Backups**.
2. Turn on **Back up machines with Time Machine**.

This includes every machine, even one you excluded with `tmutil addexclusion`. Folders excluded in Time Machine settings stay excluded.

In Terminal:

```sh
osmates backups include
osmates backups exclude
```

`osmates status` shows the setting.

The setting covers machines on other drives and survives a move. Time Machine backs up an external drive only if you include it in Time Machine settings.

Snapshots stay on this Mac and don't replace a backup.

## Export a disk

Export a disk as RAW or qcow2 to use in another app.

1. Shut down the machine.
2. Select it in the library and choose **Machine > Export Disk…**.
3. Choose **RAW** or **qcow2** under **Format**.
4. Click **Export**.

If the machine has more than one disk, choose one under **Disk**. **Storage** in the Overview shows the progress and **Cancel**.

In Terminal:

```sh
osmates vm export <machine> ~/Desktop/dev.qcow2 --format qcow2
osmates vm export <machine> ~/Desktop/data.img --disk 2
```

The export runs as a job you can follow or cancel. It reads a clone of the disk, so you can start the machine while it runs.

- In Terminal, the destination must be new, unless you add `--replace`.
- You can't export into OSMates' own library.
- A cancelled or failed export removes a new file. A replaced file is left empty.
- RAW uses only the allocated space on APFS. On exFAT it uses the full disk size. FAT32 can't store files over 4 GB.

To bring the file back, run `osmates vm import <file>`. Linux can also use `osmates vm create <name> --image <file>`, which sets it up again with cloud-init.
