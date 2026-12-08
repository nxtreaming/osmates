---
status: accepted
date: 2026-10-20
---

# ADR-0068: The newest restore image is looked up in a process of its own

## Context

The macOS scrolling suite creates its machine with `vm create --image macos`, which looks up
`VZMacOSRestoreImage.latestSupported` in `osmatesd`. On 2026-10-20 a second such create in one `osmatesd`'s life
failed at once, twice, with "The restore image catalog failed to load" (VZErrorDomain 10001, "Installation service
returned an unexpected error"). A restarted `osmatesd` created the machine.

Virtualization.framework looks the catalog up in `com.apple.Virtualization.Installation`, an XPC service it starts for
the calling process, and keeps its connection. In the failing `osmatesd` launchd ended that service with SIGKILL
("service inactive", termination 1, 9, 9) 10 minutes after the first lookup, while the host was swapping. The
connection reported an interruption, and the next lookup, once `MachineLibrary`'s 10 minutes for the newest image had
passed, could not check in with the service ("(ipc/send) invalid destination port"). A probe reproduced it: after its
service was killed, every lookup in the process failed, also lookups 2 seconds apart, while
`VZMacOSRestoreImage.image(from:)` still loaded an IPSW. In a process whose service stayed, lookups 3 seconds to
11 minutes apart all worked. Apple documents neither the service nor a way to reconnect.

## Decision

1. **A process for each lookup.** `RestoreImages.latest()` runs `osmatesd --latest-restore-image` and waits for it.
   The process looks the image up, prints it as JSON on standard output and exits 0, or says what failed on standard
   error and exits 1. Its installation service ends with it, so no lookup depends on a service ended before it.
2. **Errors.** What the process says is the error's text, so `vm create` and the creator show the framework's message
   as before. A process that says nothing gives its exit status. Cancelling the lookup ends the process.
3. **IPSWs stay in `osmatesd`.** `image(from:)` of a handed IPSW still works after the service has ended.
4. **Not used.** Retrying in `osmatesd`: every later lookup fails. The worker app: a lookup needs no window or
   machine, and the creator asks for the newest image before any creation exists.

## Consequences

- `vm create --image macos` and the creator's newest macOS work for the whole life of `osmatesd`.
- Each lookup starts a process, a fraction of a second beside Apple's catalog; the newest image is still kept for
  10 minutes.
- No canary: it would need a process with the entitlement that ends its own service; the probe's steps are above.

## Amendments

- Amends point 1 of [ADR-0017](0017-macos-machines.md): `osmatesd` looks `VZMacOSRestoreImage.latestSupported`
  up in a process of its own.
- [ADR-0090](0090-linux-machines-from-arm-disk-images.md) unpacks every disk image the same way, in
  `osmatesd --unpack-image`.
- The image cache's folder (2026-11-10). The person chooses where the image cache is: Settings > General >
  Downloaded Images, with SwiftUI's file importer set to folders, and `osmates settings image-cache move <folder>`
  or `--default`. The default stays `~/Library/Caches/OSMates/Images`. One cache holds every download, so a macOS
  restore image is still shared by build and a partial download still resumes with HTTP Range: partial files move
  with the images.
  - A chosen folder is on a local, writable APFS volume, holds nothing but the cache's entries, partial downloads and
    hidden files, and is outside iCloud Drive, OSMates' own folders, every library and every folder a machine shares.
    One that doesn't exist is made, without its parents, once the move is sure to start.
  - osmatesd records it in its defaults with a plain bookmark, found again as a library on another volume is
    ([ADR-0159](0159-machine-libraries-on-any-volume.md) point 2): the bookmark counts only on its own volume, else
    the path under that volume; a folder removed from an attached volume is made again where its parent is. No
    security scope: no OSMates process runs in App Sandbox.
  - While the folder can't be reached, downloads go to the default folder, and the status says so: `absence`
    `notAttached` or `missing` in `osmates settings image-cache`, `osmates status` and Settings. The next move takes
    what the default folder holds along.
  - The cache finds its folder again only while nothing uses it, so every path of one use leads into one folder.
  - A move is the job `move-image-cache`. It's refused while a creation runs, is claimed, is named or waits for its
    worker (a macOS installation reads its restore image from the cache to its end) and while the cache downloads or
    unpacks; no creation starts until it ends. Each item goes to another volume as `.<item>.moving`, written as a
    machine's move writes and read back by SHA-256, then `.<item>.moved`. The move commits once every copy is whole:
    the record names the new folder first, then the copies take their names and the items they came from go.
    Within one volume the commit renames. A cut move leaves the cache where it was, and the next move there keeps
    the whole copies of unchanged items; a move elsewhere discards them. A committed move cut before its renames
    ended is finished at the next use.
  - An agent can't move the cache, and its status leaves the cache out: it learns no path of the Mac's. Every folder
    of the cache is one no share or disc may be in or hold.
- Points 1 and 2 are amended on 2026-12-01: `RestoreImages.latest()` runs the lookup through `ChildProcess` in
  `OSMatesProcess`, with a limit of 2 minutes where it had none. A lookup past it, like a cancelled one, gets SIGTERM
  and then SIGKILL 2 seconds later. Amended by [ADR-0244](0244-system-tool-failures-keep-their-words.md) on 2026-12-08:
  a lookup that exits with 1 fails with the words it printed, and any other end with the command, how it ended and
  what it printed on standard error.
- The image cache's folder is amended by [ADR-0217](0217-settings-sidebar-and-search.md) on 2026-12-03: the person
  chooses it in Settings > Storage > Downloaded Images.
