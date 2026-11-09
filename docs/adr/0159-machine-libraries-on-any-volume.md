---
status: proposed
date: 2026-11-09
---

# ADR-0159: Machines live in a library on any APFS volume, and one whose volume is not attached is offline

## Context

Every machine lived in `~/Library/Application Support/OSMates/Machines` ([ADR-0014](0014-machine-bundles.md) point 1).
A Windows or macOS machine takes 30 to 100 GiB with its snapshots, and many Macs have a small internal disk.
[ADR-0047](0047-library-window-and-machine-creator.md) left out choosing another volume in the creator, Show in Finder
and a package type for bundles until bookmarks, offline volumes, a document type and a rule for copied bundles existed.
[ADR-0124](0124-machine-listing-storage-accounting-and-backups.md) left to this decision the backup setting of a bundle
that comes from another volume or comes back with its volume, the setting across a move, and the clean-up on each
volume. [ADR-0132](0132-macos-hardware-compatibility-and-icloud-identity.md) point 6 gives what a macOS machine moved to
a volume that can leave the Mac says.

Apple documents what this uses:

- Foundation: bookmarks, made with `bookmarkData(options:includingResourceValuesForKeys:relativeTo:)` and resolved with
  `withoutUI` and `withoutMounting`. A security scope is for App Sandbox, which no OSMates process runs in.
- Foundation: `mountedVolumeURLs(includingResourceValuesForKeys:options:)` with `skipHiddenVolumes`, and each volume's
  UUID, localized name, type name, and whether it is internal, removable, ejectable, local and read-only.
- clonefile(2) clones within one volume and fails with EXDEV across volumes. copyfile(3) copies a file's mode, times,
  extended attributes and ACL (`COPYFILE_STAT`, `COPYFILE_XATTR`, `COPYFILE_ACL`) and, with `COPYFILE_DATA_SPARSE`, its
  data without its holes. fcntl(2): `F_FULLFSYNC`, `F_NOCACHE`, `F_PUNCHHOLE`; lseek(2): `SEEK_DATA`, `SEEK_HOLE`.
- Uniform Type Identifiers: an exported type that conforms to `com.apple.package` is one item in Finder, and
  `UTTypeIcons` with `UTTypeIconBadgeName` and `UTTypeIconText` has macOS draw its document icon from the app's, as
  Console's `com.apple.logarchive` has it.
- AppKit: `NSWorkspace.activateFileViewerSelecting(_:)`.
- Privacy: macOS asks the person before an app reads files on a removable volume (Files and Folders, Removable
  Volumes); Full Disk Access covers it.

On this Mac (macOS 27, 2026-11-09), Foundation gives `/` and the folder of Application Support one volume, "Macintosh
HD", with one UUID, local, writable, `apfs`. `/Volumes` belongs to root and is not writable by the person.

## Decision

1. **Libraries.** The startup volume's library stays in Application Support. Any other volume holds one library, the
   folder `OSMates Machines` at its root, which `osmatesd` makes with the first machine made on it or moved to it, and
   never with its parents. Each machine is in one library.
2. **Bookmarks.** `.volumes.json` in the startup volume's library records each other library: its volume's UUID and
   name, whether the volume can leave the Mac, where it was last attached, a plain bookmark to the folder, and the
   machines it held at the last listing. Only `osmatesd` writes it, whole. A bookmark is resolved without mounting
   anything or asking the person, and counts only when it resolves onto its own volume's UUID: another volume of the
   same name is not it. A rename or another mount point is written to the record, with a bookmark made again from
   where the folder is now when Foundation calls the old one stale or it found the folder elsewhere. A registry that
   cannot be read is kept aside as `.volumes.json.unreadable` before anything is saved.
3. **Listing.** Each listing reads every attached library. A bundle is a machine only under its identifier's name, in
   the library that holds that identifier: the one it was found or put in before, else the one whose record lists it,
   else the first, the startup volume's first.
4. **Copies.** Any other bundle stays out: a "… copy.osmate" that Finder's Duplicate makes, a bundle copied into
   another volume's library, a renamed one. `osmatesd` lists, starts and writes none of them and logs each. A machine
   whose own library is not attached is offline, whatever copy another volume has. A bundle the person moved by hand
   becomes the machine where it is once its old library has no bundle of it. Opening a bundle with OSMates selects its
   machine; opening a copy says that OSMates keeps copies out of the library and that Clone makes a copy that runs.
5. **Offline.** A machine whose library is not attached is `offline`, a state of `VirtualMachineState`, in the app,
   `vm list`, `vm_list`, `vm info` and `vm_info`, with its configuration as last listed and its volume's name. Every
   other operation on it is refused with `machineOffline`, kind temporary: "<machine> is on <volume>, which isn't
   attached." and "Attach <volume> to use <machine>." Its name stays taken. A machine that runs when its volume goes
   keeps its worker's state until the worker ends, and its guest sees its disks fail. The store writes nothing into a
   bundle that is not there and makes no folder with its parents, so nothing is made again in the startup volume's
   library or under `/Volumes`.
6. **Back again.** A library that comes back is read at the next listing: its trash goes on, what a cut move, clone,
   snapshot or creation left there before it went goes as at `osmatesd`'s start (ADR-0124 point 8), and its bundles
   get the backup setting, which may have changed meanwhile.
7. **Volumes.** The listing has `volumes`: the startup volume, every other attached volume Finder shows, and each
   library's volume that is not attached, with the machines on each. A volume takes machines only when it is local,
   writable and APFS, as clones, snapshots and suspensions clone files; another is listed with why: not APFS, with its
   format, read-only, a network volume, or not attached. `vm volumes` prints them.
8. **Creation.** A request's `volume`, a name or a UUID, puts its staging bundle in that volume's library, recorded by
   UUID; none is the startup volume. A name two attached volumes have is refused, and asks for the UUID. The estimate
   and the creation's space check count on that volume the system, a copied file or ISO, and a copy of the unpacked
   image, which a library on another volume than the image cache's cannot clone. The download and the unpacked image
   go to the image cache: the space check counts them against the startup volume when the cache is there, and a
   cache elsewhere stops its download with its volume's name when it fills (ADR-0104). The creator's form has a
   Volume picker while another volume is attached, a volume that takes no machine disabled. `vm create --volume`. An
   import goes there too, and its conversion's refusal names that volume.
9. **Move.** `osmates vm move-to <machine> <volume>` (`vm move` moves the pointer), the job `move`, and Move to… in the
   Machine menu and the library's context menu, a sheet with the volumes, the room the copy needs and point 10's
   sentence, with the job's progress and Cancel in the Overview. Only a shut-down library machine moves: a running,
   suspended, temporary or busy one, and one on the volume named, are refused, checked in the machine's settings
   turn; the move then holds the machine against every other operation (`machineBeingMoved`), between the events
   `moveStarted` and `moveEnded`. The copy goes to `.<identifier>.moving` in the volume's library: each file's data
   runs are read and written in 8 MiB pieces, the gaps between them punched, the file synced with `F_FULLFSYNC`, then
   read back with `F_NOCACHE` and compared by SHA-256 of each piece with its offset. Folders and links follow, then
   each item's mode, times, extended attributes and ACL, so the backup exclusion goes along; the current backup
   setting is applied before the copy joins the library. The volume's record names the machine before the copy is
   renamed into the library, and the old bundle goes to its own volume's trash last. A cancel or a failure before the
   rename leaves the machine where it was and its copy in the volume's trash. The volume needs what each file holds,
   a clone's data counted again. An agent cannot move a machine, as it cannot compact a disk.
10. **iCloud.** A macOS machine installed from macOS 15 or later says ADR-0132 point 6's sentence when it moves to a
    volume that can leave the Mac (removable, ejectable or not internal), in the sheet and in `vm move-to`'s output and
    its `note`; the creator's form says it for a macOS machine made on such a volume.
11. **Package type.** The app exports `com.osmates.machine`, "OSMates Machine", extension `osmate`, conforming to
    `com.apple.package` and `public.composite-content`, with `UTTypeIcons`: `UTTypeIconBadgeName` the app icon
    `OSMates` and `UTTypeIconText` "Machine". A Viewer document type of rank Owner opens a bundle with OSMates.
12. **Show in Finder.** The Machine menu and the library's context menu select a library or temporary machine's
    bundle in Finder; `vm list --json` and `vm info` give its path (`bundle`) and volume. An agent gets the volume and
    no path: it works through OSMates, not the bundle's files.
13. **Shares and discs.** Every library, attached or where it was last attached, is a folder no share or disc may be
    in or hold ([ADR-0043](0043-shared-folders.md), [ADR-0152](0152-optical-disc-changes-while-running.md)).
14. **Privacy.** `osmatesd` and the workers read a library on a removable or external volume by path, and macOS may
    ask once for OSMates and once for its workers, with the reason the app and the worker give in
    `NSRemovableVolumesUsageDescription`. OSMates does not work around it.
15. **A Linux disk from the cache.** A base image is cloned into a library on the cache's volume and copied, without
    its holes, into one on another volume.

## Consequences

- Machines live on external drives. One unplugged shows offline and comes back with its volume; nothing of it is made
  again or written elsewhere meanwhile.
- A machine with snapshots takes more room after a move than before: clones stay clones only within one volume.
- A move reads the bundle's data twice and writes it once, at the slower volume's speed.
- A crash after the copy's rename and before the old bundle's trash leaves a copy with the same identifier in the old
  library, which point 4 keeps out; `osmatesd` never deletes a bundle by itself, so the person deletes it.
- A machine on a drive that never comes back stays offline and keeps its name until the drive is attached.
- A drive's library from another Mac, or from an earlier installation, is not read: OSMates reads only the libraries
  it records.
- The room warning (ADR-0110) still reads the startup volume; the room checks before a start, a clone, a snapshot, a
  growth and a compaction read the machine's own volume.
- macOS may ask about removable volumes for OSMates and its workers once each.
- The `offline` state changes the output schemas of `vm_list` and `vm_info` published in `docs/reference`. `tools/list`
  carries no output schema, and no tool's words change, so its size and digests stay as
  [ADR-0102](0102-guest-content-is-marked-and-bounded.md) measured them.

## Alternatives

- Security-scoped bookmarks: they need App Sandbox.
- A bookmark per bundle in any folder: a move within a volume would be a rename, but every form would need a folder
  choice, Finder's Duplicate could put a copy anywhere, and offline would be per bundle. One library per volume keeps
  the choice to a volume and the listing to a few folders.
- Reading every mounted volume's `OSMates Machines`: a drive someone hands over could put machines in the library.
- clonefile(2) or a rename for a move: neither crosses volumes, and each volume has one library.
- copyfile(3) for the copy: it reads nothing back, and APFS fills a gap under 16 MiB between its writes.
- Bundles named by their machine's name: ADR-0014 point 2 names them by identifier so that a rename moves nothing.
- Deleting an offline machine, or forgetting it: its files are on the drive, which can come back with them.

Tests: `FileMachineStoreVolumeTests`, `JobQueueTests.listsAMachineWhoseVolumeWentAsOffline`, `JobQueueTests.refusesEveryOperationOnAnOfflineMachine`, `JobQueueTests.anOfflineMachineKeepsItsName`, `JobQueueTests.aMachineComesBackWithItsVolume`, `JobQueueTests.movesAMachineAsAJob`, `JobQueueTests.aMacOSMachineMovedToADriveSaysWhatICloudDoes`, `JobQueueTests.refusesAMoveOfARunningMachine`, `JobQueueTests.refusesAMoveToTheVolumeItIsOn`, `JobQueueTests.refusesAVolumeNoMachineCanGoOn`, `JobQueueTests.refusesAMoveTheVolumeHasNoRoomFor`, `JobQueueTests.aCancelledMoveLeavesTheMachineWhereItWas`, `JobQueueTests.aMoveThatFailsHalfwayLeavesTheMachineWhereItWas`, `JobQueueTests.createsAMachineOnTheVolumeItsRequestNames`, `MachineLibraryTests.countsADownloadAgainstTheCachesVolume`, `MachineLibraryTests.aCachedImageIsCopiedOntoAnotherVolume`, `MachineLibraryImportTests.aConversionOutOfRoomNamesTheVolumeItWritesTo`, `AgentOperationTests.specFilesPasswordsSettingsAndSharesAreNeverAllowed`, `MachineVolumeActionsTests`, `MachineCreatorModelTests.takesTheVolumeChosenForTheMachine`, `MachineCreatorModelTests.aMacOSMachineOnADriveSaysWhatICloudDoes`, `MoveMachineScreenshots`, `AgentGateTests.anAgentLearnsNoBundlePath`, `ExplanationTextTests.kindsSayWhetherToTryAgainOrHandOverAnotherFile`, `ActionPlacementTests`, `SharedWordsTests`, `GuideTests`.
