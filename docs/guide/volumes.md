# Keep machines on another drive

Put machines on an external drive or another volume, move them between volumes and find them in Finder. A machine on a drive that isn't attached shows as Offline.

## Choose a volume

The volume must be APFS and attached to your Mac. Snapshots, clones and suspended machines rely on APFS file cloning.

`osmates vm volumes` lists the volumes and, for each one OSMates can't use, the reason, such as ExFAT, read-only or network. To use a drive formatted another way, reformat it as APFS in Disk Utility. Reformatting erases the drive.

Run:

```sh
osmates vm volumes
```

Machines on your startup disk live in `~/Library/Application Support/OSMates/Machines`. Another volume gets an `OSMates Machines` folder when you create or move the first machine there.

## Create a machine on another volume

1. Choose **File > New Machine…** (⌘N) and pick a system.
2. Choose the drive in **Volume**. It appears when another volume is attached.
3. Compare **Needed** and **Available**, then click **Create**.

In Terminal, pass the volume's name or UUID. Two drives with the same name need the UUID from `osmates vm volumes`.

```sh
osmates vm create <machine> --volume "Samsung T7"
```

Downloads go to the image cache, which is on your startup disk until you move it. Its drive needs room for the download too.

## Move a machine

1. Shut down the machine.
2. Select it and choose **Machine > Move to…**.
3. Choose a volume and click **Move**.

The Overview shows progress. Click **Cancel** to stop.

In Terminal:

```sh
osmates vm move-to <machine> "Samsung T7"
```

The original is removed only after OSMates reads the copy back and compares it. If you cancel or the move fails, the machine stays where it was.

Snapshots share space with the disk only on the same volume. After a move, each snapshot takes its own space. Check that the new volume has more room than the machine used before.

Running, suspended and temporary machines can't move. Agents can't move machines.

### macOS machines on an unplugged drive

A macOS machine on a drive you can unplug can start on another Mac. It gets a new identity there, and iCloud asks you to sign in again. See [Use iCloud](macos.md#use-icloud).

## Keep downloaded images on another drive

Restore images, disk images and installers download once into the image cache. It's in `~/Library/Caches/OSMates/Images` until you move it.

1. Choose **OSMates > Settings…** and open **General**.
2. Under **Downloaded Images**, click **Change…**.
3. Choose an empty folder on an APFS drive, or click **New Folder**.
4. Click **Move Here**.

In Terminal:

```sh
osmates settings image-cache move "/Volumes/Samsung T7/OSMates Images"
```

To bring the images back, click **Use Default Folder**, or run `osmates settings image-cache move --default`.

If you cancel, the images stay where they were. Move to the same folder again to go on from what was copied.

You can't create a machine while the images move. The folder can't be in iCloud Drive or in a folder a machine shares.

While the drive isn't attached, new downloads go to your startup disk, and Settings says so. When the drive is back, click **Move Them to “Samsung T7”** to take them along.

## Unplug and attach a drive

Shut down the machines on a drive before you eject it.

While the drive is away, its machines show as Offline in the library and in `vm list`. You can't start, change or delete them. Their names stay taken.

If you unplug a drive while a machine runs, the machine keeps running but can't read or write its disk. Shut it down, then attach the drive again.

When you attach the drive, its machines are back as they were. Renaming the drive in Finder doesn't matter.

The first time you use a removable drive, macOS asks whether OSMates and OSMates Worker can access removable volumes. Click **Allow**.

## Show a machine in Finder

Select a machine and choose **Machine > Show in Finder**. Finder shows one file with the Machine icon, named by its identifier. Opening it selects the machine in OSMates.

Don't copy a machine in Finder to run the copy. OSMates ignores such copies. To get a working copy, use [Clone a machine](clone.md#clone-a-machine). You can delete a copy in Finder.

To move a machine by hand, shut it down and move its file into the `OSMates Machines` folder of a volume that already holds machines. OSMates finds it once no copy remains in the old place.

Time Machine and external drives: see [Back up machines with Time Machine](storage.md#back-up-machines-with-time-machine).
