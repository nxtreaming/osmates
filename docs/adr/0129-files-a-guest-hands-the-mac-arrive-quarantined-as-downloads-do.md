# ADR-0129: Files a guest hands the Mac arrive quarantined, as downloads do

- Status: proposed. Roadmap SF-13. Accepted once the Debian 13 suites' quarantine checks (`AgentCore`, `Audit`,
  `AgentCoreWorkspace`, `CloudImageShare`), the macOS chain's `quarantinesWhatComesFromTheGuest` on a clone of the
  macOS base and the Windows suite's `file-copy`, `clipboard`, `shares` and `workspace` steps on a clone of the Windows
  base pass. Amends:
  - point 9 of [ADR-0032](0032-agent-protocol-2.md): bsdtar on the Mac unpacks a guest's stream without its metadata,
    apart, and what it unpacks is quarantined before it moves in;
  - point 12 of [ADR-0043](0043-shared-folders.md) and point 5 of [ADR-0045](0045-clipboard.md): a drag's and the
    clipboard's copies to the Mac are quarantined, take only the listed names and replace nothing;
  - Guest files and disks on the Mac in [the threat model](../threat-model.md#guest-files-and-disks-on-the-mac).
  Amended by roadmap FX-95 and FX-97 (2026-11-02): the stream reaches bsdtar through a pipe with `F_SETNOSIGPIPE`, as
  `ImageChild`'s input does, and bsdtar's standard error is read while it runs, through `ImageChild`'s `PipeDrain`,
  now in `OSMatesApplication`. bsdtar 3.5.3 stops reading at the archive's end and at a stream it cannot read
  (measured 2026-11-02); the write after that fails and the copy waits for bsdtar: a failure fails the copy with its
  complaint, a clean end leaves the rest of the stream unread. A SIGPIPE no longer ends `osmatesd` or the worker.
  Each caller waiting for bsdtar, and for its complaint, is answered, as a failed write may wait while a cancel does.
  bsdtar reads on past an entry it refuses and names each on standard error, 184,939 bytes for 3,000 entries; read
  only after it exited, a full pipe of them stopped bsdtar and the copy's write with it. The Mac's own packing, through
  the same `TarProcess`, stopped writing the same way on 1,500 items it could not read. A failure keeps the first
  64 KiB, read as UTF-8 with U+FFFD for bytes that are not, since bsdtar prints a guest's names as they are.
  Amended by roadmap FX-161 (2026-11-08): point 3's properties are written one at a time in each process, through one
  lock in `GuestFileQuarantine.system` that every copy goes through. Written on several threads of one process at once,
  LaunchServices kept the attribute and lost the event: the account's quarantine database had no row with the
  attribute's event identifier, and the properties read back, in that process and in a new one, as
  `LSQuarantineEventIdentifier`, `LSQuarantineIsOwnedByCurrentUser` and `LSQuarantineTimeStamp` alone, still so 5 s
  later. The item stayed quarantined, without OSMates as its agent. The probe, `docs/spikes/probes/quarantine-threads`,
  lost 8 to 142 of 320 writes in each of four runs on 2026-11-07 and 37 of 27,444 in 23 runs on 2026-11-08; with a lock
  around its writes and its reads still at once, 0 of 12,640, and four processes at once, each with its own lock, 0 of
  320 each. One at a time is also quicker: 2,400 writes took 4.3 s, against 7.7 s at once. Evidence:
  `GuestFileQuarantineTests.marksCopiesThatFinishAtOnce`, 128 copies of five files, each on a queue of its own, which
  lost 64 to 212 of 640 in each of 7 runs without the lock and none with it.
- Date: 2026-10-31
- Evidence: `GuestFileQuarantineTests`, `HostFilesFromGuestTests`, `PipeDrainTests`, `HostPathTests`,
  `JobQueueTests` (`pullsAFileAndAFolder`, `aPullWhereNoQuarantineIsKeptFails`, `runsInAThrowawayCloneAndDeletesIt`, the
  pushes), `JobQueueClipboardTests`, `ClipboardFilesTests` (`copiesToTheMacFromTheGuest`, `aDragUnpacksFromTheGuest`,
  `refusesLinksFromTheGuest`), `ClipboardSyncTests` (`filesFromTheGuestUnpackFromTheGuest`,
  `putsNoLinkTheGuestSentOnThePasteboard`), `VirtualMachineRunnerShareTests`, `WorkspaceSyncTests`,
  `RecordingExportWriterTests`, `GuestArchiveStreamTests`, `ToolSchemaTests`, `MCPStaticSurfaceTests` and
  `ThreatModelTests`. Measured on a Mac with macOS 27.0.1 and bsdtar 3.5.3 (libarchive 3.7.4) on 2026-10-31: non-root
  `tar -x` restored the extended attributes of a stream's AppleDouble entries, a quarantine with the source's flags
  among them, and `--no-mac-metadata --no-xattrs --no-acls --no-fflags` restored none; the quarantine properties gave
  the flags `0081` for every type, an attribute with an empty agent field, and a read-back with agent, bundle
  identifier and type from the account's quarantine database; set on a folder they marked the folder only, on a link
  the link only, and they worked on read-only items; the read-back set on another item reused its event; 2,000 files
  took 6.1 s through osascript's JavaScript bridge; a read-only folder moved to another parent only once writable;
  `spctl --assess` gave an unsigned app the same verdict with and without quarantine; `ditto -c -k` kept no top
  folder's quarantine where `tar -c` did; a file of mode 000 took the properties too; on a FAT32 image, tar wrote a
  `._` file of `com.apple.provenance` beside each item it unpacked, which took no quarantine, and the volume reported
  no `VOL_CAP_INT_EXTENDED_ATTR`, as devfs does where APFS reports it; bsdtar unpacked one entry 1,000 folders deep in
  1.1 s and 2,000 deep in 8.2 s, past `PATH_MAX`; `xattr -dr` failed on a file of mode 0444 and in a folder of mode
  000 until `chmod -R u+rwX`. Native, `HostFilesFromGuestTests.marksFiveThousandFiles` took about 3 s on a quiet Mac,
  up to 12 s under load, to check, plan, mark and move 5,000 empty files in 50 folders. To come, one guest
  at a time in the group run after the merge: probe gatekeeper-on-carried-quarantine on a clone of the macOS base,
  then the suites above; and the owner's drag, paste and double-click on the Mac.

## Context

- A guest's files reach the Mac by five paths: a drag off a Windows machine's window and the window's clipboard files,
  written by the worker; `osmates vm clipboard read --files`, `vm copy` and `vm_pull` of a file or a folder, and
  `osmates run --copy-out` and `vm_run`'s `copy_out`, written by `osmatesd`. A folder or the clipboard's files come as
  the guest's tar stream, which `/usr/bin/tar` unpacked in place; a pulled file comes in chunks. None carried
  `com.apple.quarantine`, so an app or a script a guest made opened on the Mac without Gatekeeper's judgment.
- The threat model keeps shares and workspace patches as they are: the person shares that folder, and OSMates writes a
  patch and applies none. Recording exports, diagnostics, screenshots, clipboard images and Quick Look's copies are
  files OSMates names and shapes from guest data.
- tar(1) says non-root extraction takes no Mac metadata or extended attributes. Measured, it takes them from a
  stream's AppleDouble entries, which a macOS guest's tar writes by default and any guest can write.
- The clipboard's copy moved whatever the stream held into the folder and checked only the listed names afterwards,
  so a guest could replace an item in a folder the person named, such as `~/.zshrc`.
- Foundation's `URLResourceValues.quarantineProperties` sets and reads the properties of LSQuarantine.h. The agent and
  bundle identifier default to the calling process's. No header names the attribute, its format or the event
  identifier the read-back carries.
- The properties of a folder do not reach what it holds. ditto gives every file and folder it unpacks from a
  quarantined archive the archive's event.
- `spctl --assess` judges a signature with or without quarantine. Quarantine is what makes macOS ask for that
  judgment when the item first opens; a macOS 27 guest showed Gatekeeper's question for an app quarantined through
  the same property ([ADR-0083](0083-notarized-releases-and-sparkle-updates.md) point 10).
- `LSFileQuarantineEnabled` quarantines the files an app creates; its reference says no more.

## Decision

1. **What is quarantined.** Every copy of a guest's file or folder onto the Mac: drags, the window's clipboard
   files, `vm clipboard read --files`, `vm copy` and `vm_pull`, `run --copy-out` and `vm_run`'s `copy_out`. They
   reach the Mac only through `HostFileSystem.extractFromGuest(into:_:)`, for a tar stream, and
   `createFileFromGuest(_:)`, for a file. A later path, MG-03's and LX-04's among them, goes through one of the two.
2. **What is not.** What a guest writes into a share, on either engine; a file in a share that a drag or the
   clipboard gives as the Mac's own path; a workspace diff's patch and report, and what `git apply` writes from them;
   recording exports, diagnostics, screenshots, `vm clipboard read --image` and Quick Look's copies.
3. **The properties.** Agent name `OSMates`, agent bundle identifier `com.osmates.OSMates`, type
   `LSQuarantineTypeOtherDownload`, through `URLResourceValues.quarantineProperties`, whichever process writes. No
   data or origin URL.
4. **One mark a copy.** The copy's root gets the properties and is read back; a read-back is success. The read-back,
   an opaque value, goes on every file and folder below; when that set fails, the documented keys with the root's
   time go instead. Links and other kinds are not marked: Gatekeeper judges what a link names. That the copy shares
   one event is observed, not relied on.
5. **Apart, on the destination's volume.** A guest's tar unpacks in the system's item replacement folder for the
   destination, resolved and opened once without links, which must be on the destination's volume. There is no
   fallback beside the destination, which a guest reaches when the destination is in a share.
6. **No metadata from the guest.** bsdtar unpacks with `--no-mac-metadata --no-xattrs --no-acls --no-fflags`.
7. **Checked and planned first.** One walk through descriptors makes the guest's folders readable, keeping their
   modes, and checks what the copy may hold. It opens one folder at a time by its path with no link on the way, so a
   stream's depth costs neither stack nor descriptors, and an item whose staged path is longer than `PATH_MAX`, which
   the quarantine could not name, refuses the copy. A plan against the destination, through descriptors that follow
   no link, refuses every conflict at any depth before anything moves: a folder against a file, a link or another
   kind, a file or a link against a folder, a folder that is there but not writable or on another volume. A refused
   copy's staging folder goes with every level bsdtar made, down with one descriptor and back up through `..` checked
   as fts(3) checks it.
8. **Marked, then moved in.** After the plan, the copy is marked; then a new name moves by one rename, a folder that
   is there is merged and left as it is, a file or a link that is there is replaced. A folder that moves whole gets
   the guest's modes back. The person's folders a copy merges into keep their modes and get no mark; a pull replaces
   their files and links of the same name, a clipboard copy or a drag replaces nothing. A cancel before the first
   rename leaves the destination as it was; the work runs off Swift concurrency's threads.
9. **Two kinds of copy.** A pull merges and replaces, as cp and scp do. The clipboard's and a drag's copies take
   exactly the names the guest listed, only files and folders, and replace nothing.
10. **A file.** `createFileFromGuest` writes the file apart in the same way, marks it and renames it into the
    destination folder, replacing a file there; a folder, or a link to one, there refuses it.
11. **Volumes.** The volume is the one of the folder the copy goes into, a volume's root included. Without native
    extended attributes (`VOL_CAP_INT_EXTENDED_ATTR`), where the system keeps them in `._` files that tar would
    unpack as the guest's, without an item replacement folder on it, or with a set that fails or no read-back, the
    copy fails before anything moves, saying why and to copy to a folder on the Mac's disk.
12. **Words.** `vm copy`, `vm clipboard read --files`, `run --copy-out`, `vm_pull`, `vm_run`'s `copy_out` and the
    guide say what arrives is quarantined as a download and how to remove it with `xattr -dr com.apple.quarantine`,
    after `chmod -R u+rwX` where items are read-only: xattr cannot change an item without u+w or enter a folder
    without u+rx.

## Consequences

- An app or a script from a guest, copied, pulled, pasted or dragged, gets Gatekeeper's judgment at its first open.
  An unsigned or ad hoc signed build from a guest is refused until the person allows it in System Settings or removes
  its quarantine.
- A guest no longer sets extended attributes, ACLs or flags on the Mac. A Finder tag, a resource fork or a signature
  a flat file keeps in an extended attribute does not come through; Mach-O signatures and `_CodeSignature` do.
- A pull appears whole or not at all at a new destination. Into a folder that is there it merges as before, but a
  conflict anywhere refuses the copy before anything moves, and the person's folders keep their own modes where
  bsdtar used to give them the stream's.
- `vm clipboard read --files` into a folder that holds one of the names fails, naming it.
- Each copy adds a row to the account's quarantine database, and the tests add rows on the developer's Mac.
- Checking, marking and moving cost about half a millisecond per item after the bytes arrive (5,000 files in about
  3 s); the measured time is recorded above.
- A copy to a volume without its own item replacement folder or native extended attributes, such as FAT, exFAT, NFSv3
  or SMB without streams, fails with its reason, where it used to work. A copy with a path longer than `PATH_MAX`
  below the staging folder fails too.
- Shares stay without quarantine: a guest that writes an app into a shared folder hands it over unjudged. A guest
  with a share of a volume's root can make OSMates quarantine a file of the person's it names, since Foundation sets
  the properties by path; modes and renames go through descriptors.
- Gatekeeper's question cannot be checked on the Mac the tests run on without answering a dialog there. The tests
  read the properties on the Mac and show the refusal in a macOS 27 guest on the quarantine OSMates wrote.

## Not chosen

- `LSFileQuarantineEnabled`: it would mark every file the app creates, OSMates' state and, on the engine, what the
  guest writes into shares through the FUSE server; nothing documents it for a launchd helper such as `osmatesd`.
- Writing `com.apple.quarantine` with setxattr: its format is undocumented ([ADR-0002](0002-public-apis-only.md)).
- A new event for every item: one row per file where ditto makes one per archive.
- Marking only the top folder: what it holds stays unmarked.
- Marking in place after tar: the person's items in a folder that is there could not be told from the guest's, and
  a guest with a share there could swap an item for a link between the walk and the mark.
- A staging folder beside the destination: a guest reaches it when the destination is in a share.
- Marking only executables and bundles: documents of some types open programs too; ditto marks everything.
- `spctl --assess` as the check: its verdict does not depend on quarantine.
- A data or origin URL: the guest path is the guest's text, and an origin URL's app must show the resource.
- A per-machine setting or a flag to skip quarantine: downloads have none; `xattr -dr` is the person's way.
- Copying unmarked to a volume that keeps no quarantine, and saying so: the person would get a guest's app unjudged
  where they asked for nothing different.
