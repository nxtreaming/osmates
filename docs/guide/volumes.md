# Keep machines on another drive

Put machines on an external drive or another volume, move them between volumes and find their files in Finder. A machine whose drive isn't attached shows as Offline until you attach it again.

## Choose a volume

Machines live in a library on an APFS volume. The library on your startup disk is in `~/Library/Application Support/OSMates/Machines`. Any other APFS volume gets a library in its `OSMates Machines` folder when you create or move the first machine there.

The volume must be APFS and attached to your Mac, because snapshots, clones and suspended machines rely on APFS file cloning. OSMates lists other volumes with the reason it can't use them, such as ExFAT, read-only or a network volume. To use a drive formatted another way, reformat it as APFS in Disk Utility first. Reformatting erases the drive.

From Terminal:

```sh
osmates vm volumes
```

## Create a machine on another volume

1. Choose File > New Machine… (⌘N) and pick a system.
2. In the form, choose the drive in Volume. It appears when another volume is attached.
3. Check Needed and Available for that volume, then click Create.

From Terminal, add `--volume` with the volume's name or UUID. Two drives with the same name need the UUID that `osmates vm volumes` shows:

```sh
osmates vm create dev --volume "Samsung T7"
```

Downloads stay in OSMates' image cache on your startup disk, so the startup disk needs room for the download, and the chosen volume needs room for the machine.

## Move a machine

1. Shut the machine down.
2. Select it and choose Machine > Move to…, or Control-click it.
3. Choose a volume and click Move.

The Overview shows the progress, with Cancel. From Terminal:

```sh
osmates vm move-to dev "Samsung T7"
osmates vm move-to dev "Macintosh HD"
```

OSMates copies the machine, reads the copy back and compares it, and only then removes the original. If you cancel the move, or it fails, the machine stays where it was. A move takes longer for a large machine, because the copy is written once and read twice.

Snapshots share space with the machine's disk only on the same volume. After a move, each snapshot takes its own room, so a machine with snapshots needs more space on the new volume than it took before.

Running, suspended and temporary machines can't move. Agents can't move machines.

### Move a macOS machine to an external drive

A macOS machine on a drive you can unplug can start on another Mac. If it does, it gets a new identity there, and iCloud in it asks you to sign in again. The move sheet and `vm move-to` say so. See [Use iCloud](macos.md#use-icloud).

## Unplug and attach a drive

Shut down the machines on a drive before you eject it. While the drive isn't attached, its machines show as Offline in the library, `vm list` and `vm_list`. OSMates can't start, change or delete them, and their names stay taken. Nothing of them is made again on your Mac.

If you unplug a drive while a machine on it runs, the machine keeps running until you shut it down, but its system can't read or write its disk. Shut it down, then attach the drive again.

When you attach the drive again, its machines come back as they were. A drive renamed in Finder, or attached as "Samsung T7 1", still works.

The first time OSMates uses a removable drive, macOS may ask whether OSMates and OSMates Worker can access files on a removable volume. Click Allow.

## Show a machine in Finder

Select a machine and choose Machine > Show in Finder, or Control-click it. Finder shows the machine as one file with the Machine icon, named by its identifier. Opening it selects the machine in OSMates.

Don't duplicate or copy a machine in Finder to run a copy. OSMates keeps such copies out of the library, never starts them and never changes them. To run a copy, use [Clone](snapshots.md#clone-a-machine). You can delete a copy in Finder.

To move a machine by hand, shut it down and move its file into the `OSMates Machines` folder of a volume that already holds machines. OSMates finds it there once no copy remains where it was.

## Back up machines on another drive

The [Time Machine setting](app.md#back-up-machines-with-time-machine) applies to every library, including those on other drives. A moved machine keeps the setting. Time Machine backs up an external drive only if you include it in Time Machine settings.
