---
status: proposed
date: 2026-10-11
---

# ADR-0043: Windows machines see folders of the Mac through virtio-fs, and files drag both ways across their window

## Context

Windows guests need shared folders and drag and drop. The ways a Windows guest could see a folder of the
Mac:

- The Mac's SMB file sharing, read by Windows' own client. An administrator turns it on for the whole Mac, it serves
  the network rather than one machine, and the guest needs a macOS account's password.
- WebDAV, rejected for its file size limits and lock errors.
- The guest agent's copies ([ADR-0045](0045-clipboard.md), `vm copy`), which move files once and keep no folder in
  step.
- A virtio-fs device (VIRTIO 1.3, 5.11), which QEMU and Virtualization give their guests, with virtio-win's `viofs`
  driver and its `virtiofs.exe` service, which runs on WinFsp.

`viofs` is available for Windows 11 on Arm in virtio-win 0.1.302, attestation-signed from the dashboard submission
of the `viogpudo` and NetKVM the engine already loads ([ADR-0030](0030-virtio-gpu.md),
[ADR-0042](0042-virtio-net.md)). WinFsp 2.1's Arm64 driver is attestation-signed the same way; its signing
certificate ran out on 2025-10-08, after the timestamp of its signature. WinFsp is GPLv3 with an exception for free
software, which may hand on WinFsp's unmodified installer if it names WinFsp with a link to its repository in its UI
and documentation, and is not linked or distributed with proprietary software. OSMates is MIT, and its official
builds are too. There is no Arm64 guest tools installer: drivers install with `pnputil`, the service with `sc`, as the
project's wiki describes.

What `virtiofs.exe` asks of a device and a server, from its source at `mm322`, the tag of build 302:

- It speaks FUSE 7.31 and sends `INIT`, `DESTROY`, `LOOKUP`, `FORGET`, `GETATTR`, `SETATTR`, `OPEN`, `OPENDIR`,
  `CREATE`, `READ`, `WRITE`, `READDIR`, `READDIRPLUS`, `RELEASE`, `RELEASEDIR`, `FLUSH`, `FALLOCATE`, `MKDIR`,
  `RMDIR`, `UNLINK`, `RENAME`, `RENAME2`, `SYMLINK`, `READLINK` and `STATFS`. It lists directories with `READDIRPLUS`
  only. It keeps every node a lookup, a creation or a listing gives it until it deletes the node's file, its service
  stops or the guest restarts: it sends `FORGET` only after a delete. It reads a listed link's target by the link's
  node. It opens the volume's root by looking up `.` in it.
- It turns a path on its drive into one from the volume's root, the share's folder included, and refuses one longer
  than 259 bytes in UTF-8 (`MAX_PATH`), whatever Windows' long-path setting.
- It renames with `RENAME2` and falls back to `RENAME` only on `EINVAL`. It turns `EPERM` and `EACCES` into Access
  denied and a few others into their NT status, by the numbers of Microsoft's C runtime, which differ from Linux's for
  `ENAMETOOLONG`, `ENOSYS` and `EOPNOTSUPP`; every other error is a general failure.
- `CREATE` carries the access mode and `O_EXCL`, without `O_CREAT`. `SETATTR` sets the mode to 0664, or 0444 for a
  read-only file. A mode without write permission shows as `FILE_ATTRIBUTE_READONLY`.
- It deletes a file or a folder when its handle closes, where WinFsp drops the error. WinFsp refuses the delete
  earlier only for a read-only attribute.
- It labels the volume with the device's tag, mounts it at the first free letter from `Z:` unless told otherwise, and
  reads its settings from `HKLM\Software\VirtIO-FS`. It waits for the device by itself. A service that a trigger
  starts gets an argument, which it rejects.
- `viofs` puts a request of up to 1024 descriptors in an indirect table, and fails one that does not fit the ring.
- It reads the file a flush names without checking that there is one, as upstream's master still does, and WinFsp
  names none to flush the whole volume: a flush of the drive, as `FlushFileBuffers` on `\\.\Z:`, ends the process
  with an access violation. Windows flushes every volume before it hibernates, and Windows 11 hibernates its kernel
  at a shutdown for Fast Startup, so the power button ends the service; the next start resumes Windows, which does
  not start an automatic service again. Had the service lived, it would keep a FUSE session the host ended with the
  machine.
- `viofs` locks a read's buffer, an address in `virtiofs.exe`, in the handler of an I/O queue that takes one request
  at a time, as upstream's master still does. The queue lets a request go after its caller has the answer, so the
  next read can reach it first, even one from the same thread. The queue then hands that read over in the DPC that
  completed the last request, at `DISPATCH_LEVEL` in whatever thread the DPC interrupted, where the lock fails:
  `virtiofs.exe` gets `ERROR_SWAPERROR` and fails the read with `STATUS_IN_PAGE_ERROR`. Each request is a chance, the
  more so while the Mac keeps the guest's processors waiting.

Linux's own client and EDK2's `VirtioFsDxe`, which the engine's firmware has, send `BATCH_FORGET`, `FSYNC` and
`FSYNCDIR` too, and EDK2 needs `DO_READDIRPLUS` and a `max_write` of 4 KiB or more. Linux keeps nothing for an entry
of `READDIRPLUS` whose node is 0, and looks it up when it needs it.

The guest is untrusted. A Mac program that opens a path the guest named follows any link on it. A share that held the
machine library would give a guest every machine's disks, its own among them, and one that held the image cache the
firmware and disks new machines are made from. A Mac folder has two paths where a firmlink joins the system and data
volumes: `/Users` is `/System/Volumes/Data/Users`, and `F_GETPATH` gives the first. macOS asks the person before a
process reads Documents, Desktop or Downloads, and only the process that opens a folder is asked.

The window of a machine on the engine took no keys or clicks; keyboard input and capture are planned. A file
dragged from Finder can still be dropped on it: a view that registers for file URLs gets them. A drag that begins in
Windows is OLE's: the source's process keeps the pointer, and asks the window under it, of any process, whether it
takes the drag's data object, which that window can read. A drag of the Mac begins in a mouse event of the view it
leaves, and `NSFilePromiseProvider` hands the receiver a file that is written only once dropped.

## Decision

1. **Drivers.** `viofs.inf`, `.cat`, `.sys` and `virtiofs.exe`, from `viofs/w11/ARM64` of virtio-win 0.1.302, are in
   `ThirdParty/virtio-win/viofs`, unchanged, and WinFsp 2.1's `winfsp-2.1.25156.msi` and `License.txt` in
   `ThirdParty/winfsp`, with SHA-256 digests that a test checks. `WindowsDriver.fileSystem` and
   `WindowsInstaller.winFsp` name them; the build copies them into the app's `WindowsDrivers`, and the store puts them
   and virtio-win's license on the answer disc.
2. **First logon.** Before the agent's `install`, the first logon adds `viofs` with `pnputil`, installs WinFsp with
   `msiexec /qn /norestart`, copies `virtiofs.exe` to `C:\Program Files\OSMates`, sets `CaseInsensitive` 1 and
   `FileSystemName` `NTFS` under `HKLM\Software\VirtIO-FS`, and creates `VirtioFsSvc` with `sc` as the wiki does:
   started automatically, depending on `VirtioFsDrv`, with its path quoted, and no trigger. Names that differ only in
   case are one, as Windows programs expect and as the Mac's default volumes have it. `NTFS` follows upstream's wiki,
   which says running a program as administrator from a share needs it, as Samba's shares do; that was not tried
   here. It also turns hibernation off with `powercfg /hibernate off`, Fast Startup with it, so the power button shuts
   Windows down and the next start boots it, and gives `VirtioFsSvc` the failure actions of the agent's service: a
   restart 5 seconds after it ends, three a day. This amends ADR-0024, point 3.
3. **Device.** `VirtioFileSystem`, device type 26, class `018000h`, with the tag `osmates`, one request queue of
   1024 and a high-priority queue of 256. Every engine machine has one, so shares come and go while it runs. A
   doorbell schedules the device's queue, which copies each request into host memory with the device's lock held,
   has the file server answer it without the lock, and writes the reply under the lock only if no reset came since
   (`unlessReset`). A reset ends the server's session once the passes before it end, or before the first request
   after it when a pass queued earlier serves that.
4. **Slots.** The file system takes the slot after the network device, so the devices before it keep theirs: the
   disks from 2, then the GPU, the network device and the file system. A machine has 27 disks at most. This amends
   ADR-0042, point 2.
5. **File server.** `FUSEServer`, in a module of its own, `OSMatesFUSE`, answers in the worker; the composition root
   gives it to the device as `HypervisorEngine.FileServer`, of standard library and domain types.
   - Its root is read-only and contains one folder per share. `INIT` answers 7.31, `max_write` 1 MiB, `max_pages` 256,
     `max_readahead` as asked up to 1 MiB, `time_gran` 1, and of the flags asked `DO_READDIRPLUS`, `MAX_PAGES`,
     `BIG_WRITES` and `ATOMIC_O_TRUNC`; a minor below 31 is refused.
   - It serves `virtiofs.exe`'s requests and `BATCH_FORGET`, `FSYNC` (`F_FULLFSYNC`) and `FSYNCDIR`. Anything else
     gets `ENOSYS`. Entries and attributes are valid for a second, and it caches nothing, so two machines on one
     folder see each other's writes.
   - A directory's handle reads the host's listing as the guest pages through it, with each entry's index as its
     offset, and offset 0 reads it again; a listing keeps one entry at a time. `READDIRPLUS` gives node 0 to an
     entry the guest has no node of yet, but for a link, so a listing takes no nodes.
   - `FALLOCATE` takes `KEEP_SIZE` and `PUNCH_HOLE`: `F_PREALLOCATE` adds what the file has not allocated, and
     `F_PUNCHHOLE` frees whole blocks of the volume, with zeros written at either end. Other modes get
     `EOPNOTSUPP`.
   - `RENAME_NOREPLACE` and `RENAME_EXCHANGE` are `renameatx_np`'s `RENAME_EXCL` and `RENAME_SWAP`, other flags
     `EINVAL`. A rename between two shares gets `EXDEV`, so a node stays in its share for its life.
   - `STATFS` gives a share's volume, and at the root the first share's by name. `DESTROY` and a reset end the
     session: its nodes and files go, the shares stay.
6. **The guest is untrusted.**
   - A node is its share, its parent node, its name and the device and inode the host gave at its lookup. Every open
     is one name under a directory's descriptor with `O_NOFOLLOW` and `O_NONBLOCK`, and is checked against the node's
     identity once open. A name that is empty, `.`, `..`, contains `/`, or is longer than `NAME_MAX` is refused, except
     that `LOOKUP` takes `.` as the directory itself and `..` as its parent, the root being its own.
   - Directory nodes keep a descriptor, 1024 at most, the least recently used closed first but never one the request
     in progress uses. A node without one opens again by name from the nearest directory above it that has one,
     which keeps two open at a time, and is gone (`ENOENT`) when what has a name on the way is another file, or the
     way leads back to it. A directory the host renames inside its share stays reachable while it has one.
   - It never follows a link: `LOOKUP` returns the link, `READLINK` its text, and a link as a parent is `ENOTDIR`.
     `SYMLINK`, `LINK` and `MKNOD` get `EPERM`. It opens only regular files and directories, so a pipe cannot block it.
   - 262144 nodes and 4096 open files at most, then `ENFILE` and `EMFILE`; at the bound, the nodes whose name went to
     another file or away go first, unless a file of them is open or a node below them is known. The worker raises
     its open-file limit to the system's limit for a process. Lengths agree with the request's bytes, and names end
     inside them.
   - Flags, modes and errors are Linux's, and translated. `CREATE` gets `O_CREAT`. Set-user-ID and set-group-ID bits
     are cleared, a change of owning account is `EPERM`, and files belong to the user the worker runs as. An inode carries its
     share's slot in its top byte, so two shares on two volumes do not collide.
   - The root and a read-only share answer every change with `EACCES`, which Windows shows as Access denied; `EROFS`
     would show as a general failure. A read-only share's files and folders show no write permission, so Windows
     refuses a delete there instead of losing its error. The nodes and files of a share removed while the machine
     runs answer `ENOENT`.
   - The worker opens a share's folder, follows the person's path there, and leaves the share out when the folder's
     path on its volume (`F_GETPATH_NOFIRMLINK`) contains or is inside another share's or a protected folder: the
     machine library and the image cache, which `osmatesd` hands the worker with the machine
     (`MachineAssignment.protectedFolders`). A protected folder that does not exist yet is read through the nearest
     folder above it that does.
7. **Shares.** A machine's `shares` (`SharedFolder`): a name, a folder of the Mac and read-only or not; none by default.
   - A name is 1 to 64 Unicode scalars and 255 bytes in UTF-8 at most, letters, digits, spaces, `-`, `_` and `.`,
     not beginning or ending with a space or a dot, not a Windows device name, and unique ignoring case. A folder is
     an absolute standardized path. No folder is inside another, ignoring case. A folder neither contains nor is inside
     the machine library or the image cache. A machine has 64 at most.
     `osmatesd` checks the path only and never opens it, so that macOS asks the worker, which opens it.
   - Machines on Virtualization.framework, the library's Linux and macOS ones, refuse shares until shared-folder support is added, and say so.
   - A clone keeps its source's shares; a throwaway run has none (`vm_run`, `osmates run`). This amends ADR-0033,
     points 3 and 7.
8. **Changes.** `MachineSettingChange.share`, which adds a share or replaces the one of its name, and `.unshare`, the
   path of ADR-0045: `osmatesd` checks the change, the running machine's worker applies it, then `osmatesd` records it.
   A machine's changes go one at a time, in `osmatesd` and in the worker, each checked against and applied to what
   the one before left. `osmates vm set <vm> --share name=folder [--read-only] --unshare name` makes them. A folder
   the worker cannot open fails the change, and the guest keeps the shares it had. At start, such a share is left
   out, and the machine's status and its events (`shareUnavailable`) say why. `vm info` and `vm_info` list the
   shares, the guest's drive and what the guest does not see. No MCP tool adds or removes a share; granting one
   requires approval.
9. **Where Windows mounted them.** `guest/info` gives `sharesRoot`, the root of the fixed drive whose label is the
   device's tag, once the service has mounted it; the host refuses one that is not a drive root. `disk/flush` writes
   the fixed volumes with extents on a disk (`IOCTL_VOLUME_GET_VOLUME_DISK_EXTENTS`), which the shares' drive has
   none of, so a snapshot leaves the service alone. This amends ADR-0032, point 5.
10. **Drag and drop, Mac to guest.** The display of a Windows machine on the engine takes file URLs dragged from the
    Mac, at the pixel of the display under the drop. The runner keeps the machine's input turn, gives a file in a
    share the guest can open there as its path on the share's drive, copies the others into a new folder of the
    user's staging folder as ADR-0045 does (its limits), and has the agent drop them: `drop/files` `{paths, x, y}`
    answers `{effect}`, `none`, `copy`, `move` or `link`. A helper for that one request, in the user's session, makes
    the shell's own data object with `CF_HDROP` and `Preferred DropEffect` copy, puts the pointer at the pixel and
    presses the left button there with `SendInput`, on a window of its own, topmost and never activated. OLE brings a
    drag to another program's window only while a button is down, and `DoDragDrop` begins only once its thread has a
    mouse message, as an app calling it on a press has: the press stays queued until `DoDragDrop` takes it, and the
    helper's window closes at the drag's first turn, leaving the window below under the pointer. The helper's drop
    source lets the button go and drops once that window takes the files, and cancels when it has not within 2
    seconds; it offers copy and link, so a share's file is never moved. Explorer copies the files before the drop
    ends. `-32008` when nobody is signed in or the screen is locked. The window's subtitle says how the copy goes, and
    an alert why a drop failed. This amends ADR-0041, point 4.
11. **The person's pointer.** While its window is key, the display's view of a machine on the engine hands the
    person's pointer to the guest's USB tablet, in order: moves over the frame, the five buttons, and the wheel, a
    mouse's line or a trackpad's 40 points to a notch. A press takes a button down at the pixel under it; while a
    button is down, a pointer off the frame keeps the guest's at the nearest pixel of the display's edge. The view
    hands it to the runner through a stream of the machine's own, apart from its events, and the runner sends it in
    the input turn as any caller's input, so the pointer a resize puts back is where the person left it (ADR-0044).
    After a drop the tablet goes to the drop's pixel, where the agent left Windows' pointer. The Mac's pointer hides
    over the frame, where the guest draws its own. Keys, modifiers among them, need keyboard support.
12. **Drag and drop, guest to Mac.** When a drag of the left button leaves the view, the runner keeps the input turn
    and asks the agent once: `drag/files` `{x, y}` answers `{files}`, each `{path, folder, count, bytes}` measured as
    the clipboard's files are, none when nothing drags files. A helper for that one request opens a window over every
    display, topmost and never activated, of alpha 1, since one of alpha 0 lets the pointer through, registers it as
    an OLE drop target, and moves the pointer a pixel and back so that OLE brings it the drag. It reads `CF_HDROP` in
    `DragEnter`, answers `DROPEFFECT_NONE` throughout, and lets the left button go with `SendInput`, so the drag
    ends there with nothing dropped; a source that goes on gets Escape. A drag without `CF_HDROP` goes on. The host
    refuses more than 1000 files, a path that is not absolute, a drive, and two names that are one ignoring case. A
    file in a share that folders lead to goes to the Mac as its own path there, by the names its folders contain, which
    the host reads with `getattrlist`: Explorer gives the names of a share's folders in capitals. The others, within
    the clipboard's limits together, go as file promises: once the person drops one, the agent's archive packs it as
    the user, and it unpacks into a hidden folder beside where it was dropped and moves there. The view lets the
    guest's button go and begins the Mac's drag from its last move. When another app takes the file, AppKit asks the
    promise's delegate for its queue on a queue of File Coordination's, though the SDK marks the method main actor, so
    the view answers it, and the file's name, off the main actor. The window's subtitle says how the copy goes, and an
    alert why a drag or a copy failed. This amends ADR-0041, point 4.
13. **Clipboard.** Through the window's clipboard, a file in a share crosses as its path both ways, without a copy,
    when folders lead to it there with no symbolic link on the way: the guest's `CF_HDROP` names it on the share's
    drive when no name on the way is one Windows cannot represent, a device's among them, and the Mac's pasteboard gets the
    share's own path. A folder's file URL ends with a slash, which is left out. The others are copied as ADR-0045 has
    it. `vm clipboard read --files` and `write --files` copy every file, as they say. This amends ADR-0045, point 5.

## Consequences

- A Windows machine shows a drive labelled `osmates`, `Z:` unless that letter is taken, empty until a share is added.
  A share added or removed while it runs shows in the next listing of the drive.
- Moving a file between two shares fails in Windows with a general error; copying works. `virtiofs.exe` reads error
  numbers as its C runtime numbers them, which differ from Linux's past 34: a name too long shows as a general
  failure. A symbolic link shows as one, and opening it fails with an invalid name, its target being a Mac path.
- A rename in Windows that changes only the case of a name in a share succeeds and changes nothing: names that differ
  only in case being one (point 2), `virtiofs.exe` sends no request for it. Renaming through another name, or on the
  Mac, changes it.
- On a Mac volume that tells case apart, a file of a share that Windows names in another case, as Explorer names a
  share's folders, is copied to the Mac by a drag or the clipboard rather than given as its path.
- A delete the Mac refuses in a writable share, a file the user cannot delete there, seems to succeed in Windows and
  the file shows again in the next listing.
- Programs that expect NTFS may misbehave on a share: there are no alternate streams or security descriptors, and
  upstream calls case insensitivity unfinished.
- `virtiofs.exe` keeps every file and folder it opened or created until it deletes it, its service stops or the
  guest restarts: past 262144 of them, beyond those whose name went to another file, opening or making another fails
  with a general error until then. Listings still show every entry.
- In Windows, a path on the share drive longer than 259 bytes in UTF-8 below the drive's root, the share's name
  included, can be neither opened nor created, whatever Windows' long-path setting: an upstream `virtiofs.exe` limit.
  Copying a deeper tree into a share fails partway, and Vietnamese names, two or three bytes a letter, reach it
  sooner.
- A read of a share's file in Windows can fail with "Error performing inpage operation", the `viofs` lock of Context:
  most often with several reads of a share at once and while the Mac is busy. The Mac's file is not affected, and
  reading again works. `vm copy` of a file and `vm clipboard read --files` read again by themselves; a folder copy can
  still fail. From the code alone a read could rarely return wrong bytes without an error; no test has shown it.
  virtio-win tracks it in issue 1659 ([ADR-0062](0062-share-reads-that-viofs-fails.md)).
- Two machines can share one folder, and see each other's writes within a second, with no locks between them.
- A snapshot and a revert cover the disks, not the shares: what a guest wrote to a share stays.
- The display, the network and the shares rest on attestation signatures, which Microsoft calls testing ones. If
  Windows stopped trusting them, all three would go together; the agent would still copy files.
- The app carries GPL software, WinFsp's unmodified installer, under its exception. The README and the app's notices
  name WinFsp and link its repository, each release offers WinFsp 2.1's source beside the app, and OSMates
  is not distributed with proprietary software while it carries WinFsp. A Mac App Store edition has no
  Windows shares.
- The home folder cannot be shared, since it contains the machine library and the image cache; its subfolders can, but
  for those on the way to them.
- A share in Documents, Desktop or Downloads makes macOS ask the person once, for the worker. The machine's start
  waits for the answer, and a denial leaves the share out. That is still to check by hand.
- A machine keeps the `viofs`, `virtiofs.exe` and WinFsp it was installed with, as it keeps NetKVM: newer ones, or
  these on a machine installed before this, go in with `pnputil`, `msiexec`, `sc` and `powercfg` by hand, or the
  machine is created again.
- `vm stop` shuts Windows down and `vm start` boots it: no Fast Startup, and no hibernation file on the disk.
- A guest program that flushes the shares' drive ends `virtiofs.exe`. Windows starts it again 5 seconds later, and
  what was open on the drive is lost.
- The firmware's `VirtioFsDxe` binds the device, and lists it as a boot option after Windows Boot Manager.
- Linux guests on the engine mount the device with `mount -t virtiofs osmates <folder>`. Linux keeps inodes, so a large
  walk there can reach the node bound too.
- A file dropped from outside the shares is a copy in the user's staging folder, which the next copy of files to the
  guest's clipboard prunes; Explorer copies a drop at once, and programs open theirs.
- A drop that Explorer takes longer than the helper's 10 seconds to copy, as a share's file of several GB, shows as
  failed in the window's alert while Explorer goes on copying.
- A copy Explorer makes of a share's file or folder named by its path, as from a drop or a paste, takes its name in
  capitals, and Explorer's address bar shows a share's folders so: `virtiofs.exe` reports no normalized names to
  WinFsp. The contents of a copied folder keep their names.
- A drop presses the guest's left button for the moment of the drag, at the drop's point.
- The person's pointer and an agent's input reach the guest's tablet together, as they reach a Virtualization.framework
  machine; taking control is to let the person take over from an agent. The person's pointer waits while a paste, a drop or a
  drag off the window keeps the input turn. Then the moves that waited in a row go as the last of them and the
  scrolls as one, and a button let go of on the Mac goes up, at the display's edge if the display shrank meanwhile.
- Selecting several files with Shift or Control waits for keyboard support; a rubber-band selection works.
- A file dragged to the Mac from outside the shares copies when it is dropped, and the receiver waits for it.
- A drag carried off the window ends in the guest even when the person brings it back; a drag without files, of text
  or of a zip folder's contents, stays in the guest at the display's edge.

## Measurements

Still to measure in the Windows suite's `shares` step on a clone of the Windows base: 1,000 files of 1 to 2 KB read
twice in a share and twice in a copy on the machine's disk.

Run as administrator on a program in a share (point 2), on a clone of the Windows base, Windows 11 build 26300,
2026-11-21: `Start-Process -Verb RunAs` failed before any consent prompt with "This command cannot be run due to the
error: The volume does not contain a recognized file system" (`ERROR_UNRECOGNIZED_VOLUME`, 1005). `FileSystemName` was
`NTFS`, `virtiofs.exe` ran as LocalSystem, no `consent.exe` ran, and the program wrote nothing. An earlier run saw the
same failure without its text. The amendment of 2026-11-22 below records the answer.

## Amendments

- Amends point 2 of [ADR-0042](0042-virtio-net.md) (the slots and the number of disks), point 3 of [ADR-0024](0024-windows-machines.md) (what the
  first logon installs), points 3 and 7 of [ADR-0033](0033-clones-and-runs.md) (what a clone and a throwaway run get), point 4 of
  [ADR-0041](0041-programs-on-the-users-desktop.md) (what a helper for one request serves), point 5 of [ADR-0032](0032-agent-protocol-2.md) (the volumes `disk/flush`
  writes) and point 5 of [ADR-0045](0045-clipboard.md) (files in a share). Uses the virtio transport of ADR-0042.
- [ADR-0046](0046-hypervisor-disk-io.md) point 10 says what a paused machine does with shares, drops, drags and the window's input.
- Point 11 is amended by [ADR-0048](0048-the-machine-window.md): the view takes the person's keys too, modifiers among them, in the
  same input turns, so Shift and Control select several files.
- Point 6 is amended by [ADR-0056](0056-ssh.md): the folder of OSMates' ssh configuration is protected too.
- The read failure in Consequences is [ADR-0062](0062-share-reads-that-viofs-fails.md)'s: the guest agent reads again, and the suite records it,
  until virtio-win ships its fix.
- [ADR-0064](0064-hypervisor-memory-and-suspend.md) saves the FUSE session, nodes and open files with a snapshot's memory and opens them again at
  its restore.
- The clone rule is amended by [ADR-0077](0077-agent-permissions-approvals-and-leases.md): shares are `host_transfer` for an agent, and an agent's clone gets
  none.
- [ADR-0079](0079-snapshots-and-machine-settings.md) puts shares in the Settings window, whose Read Only switch replaces a share with the same
  name.
- Points 5, 7 and 9 are amended by [ADR-0082](0082-workspaces-and-shares-on-virtualization.md): a time equal to the file's at 100 ns is left as it is,
  machines on Virtualization.framework take shares, and `sharesRoot` is the mount point in Linux and macOS.
- macOS machines (2026-11-10): points 10 and 12 stay Windows' only. The macOS session helper got the clipboard and
  desktop programs ([ADR-0045](0045-clipboard.md) point 12, [ADR-0041](0041-programs-on-the-users-desktop.md)), not
  drag and drop: `drop/files` and `drag/files` still answer `-32007` there, and a macOS machine's window takes no
  drop. Doing it needs an AppKit event loop and windows in the helper, an `NSDraggingSession` begun from a press the
  helper posts at the drop's point, and a destination window at the edge a drag leaves by, each a class the helper
  makes through the Objective-C runtime, then guest checks of each. Until then the person copies and pastes files or
  uses a share, which the guide's limits page says.
- Points 10 and 12 are amended later on 2026-11-10 for macOS machines, which the amendment above left to Windows: a
  macOS machine's window takes files dropped on it and drags carried off it, through the runner's and the worker's paths
  that Windows uses (`FileDropHandler` and `FileDragOut`, which both engines take from the worker). The session helper
  of [ADR-0081](0081-macos-accessibility-tree.md) is an NSApplication of the accessory policy, with no Dock icon, whose
  run loop holds the main thread; its connection runs beside it, and work reaches the run loop through a source in the
  common modes, which a drag's tracking runs too. macOS begins a drag only at a press, and a drag finds a window only as
  the pointer moves. The helper cannot make either without the person's Device Control grant, so the host sends both
  through the machine's pointing device, once `drag/ready` answers that the helper's window waits. The guide's limits
  page names Linux instead, whose window takes neither.
  - Drop: `drop/files` takes absolute POSIX paths of at most 1024 bytes, which the helper refuses unless the user sees
    them. It shows a borderless, nearly clear, non-activating panel at the screen saver level, 32 points square under
    the point, holding the files. The runner presses the left button there, moves 4 pixels aside and back 50 ms
    later, and lets go 50 ms after that, in its input turn. The press begins an `NSDraggingSession` of the files'
    URLs, the panel's view its source, offering copy and link; the panel orders out as the drag begins, so the drop
    lands in whatever app is under the pointer. The answer is the drag's operation once it ends: none without a
    press within 3 seconds, and an error when the drag has not ended 8 seconds after it began. A press that went
    down goes up whatever fails.
  - Drag: `drag/files` shows such a panel along the edge the drag left by, its length and 16 points deep, registered
    for file URLs. The machine's view keeps the guest's pointer at the display's edge for the person's drags off it,
    and moves it 4 pixels aside and back once `drag/ready` answers. The panel reads the file URLs of the drag that
    enters it and takes nothing; the helper answers with them at once, measured as the clipboard's files are, and
    keeps the panel until the drag ends there or 8 seconds pass. With files, the view lets the guest's button go
    there, so the guest's drag ends on the panel with nothing dropped, and begins the Mac's drag as Windows' does.
    Nothing with file URLs entering within 2 seconds is no files: the panel goes at once and the drag goes on
    beneath.
  - `-32008` to each of the three calls with nobody signed in at the screen and while it is locked, by AX's rule
    (ADR-0081 point 8). When `drag/ready` fails, the host reports the drop's or the take's own error if that failed
    too, since it says why no window showed. The host takes POSIX paths from a macOS agent, of distinct names
    ignoring case, and quarantines what the drag copies, as
    [ADR-0129](0129-quarantining-files-transferred-from-guests.md) has it.
  - The helper's classes, a view that begins the drop's drag and is its `NSDraggingSource`, and a view that is the
    take's `NSDraggingDestination`, are made at run time with `objc_allocateClassPair`, `class_addMethod`,
    `class_addProtocol` and `objc_registerClassPair`: `objc2`'s packages still have no license file
    ([ADR-0045](0045-clipboard.md) point 12, [ADR-0087](0087-open-source-notices-and-sbom.md) point 4).
  - The person's pointer reaches a macOS guest at once, as Virtualization.framework's view takes it: moved during the
    host's tenth of a second of input, it moves the drag.
- The consequence on WinFsp's notices and source is [ADR-0087](0087-open-source-notices-and-sbom.md)'s: Help > Acknowledgments shows the notice
  and the link, and each release puts GitHub's archive of the tag `v2.1` beside its disk image.
- Point 6 is amended by [ADR-0098](0098-persistent-audit-trail-with-hash-chains.md): OSMates' own folders, `~/Library/Application Support/OSMates` and `~/Library/Caches/OSMates`, are protected
  besides the library, the image cache and the ssh configuration's folder.
- Point 11 is amended by [ADR-0113](0113-precise-scrolling-and-relative-pointer-capture.md): the person's wheel turns by parts of a notch in the guest's unit,
  momentum included, and a pinch is Ctrl and the vertical wheel.
- Amended by [ADR-0114](0114-windows-driver-updates-and-display-recovery.md): the driver pass stops `VirtioFsSvc`, updates `viofs` and `virtiofs.exe`, sets
  the service as the first logon does and starts it again, each stop and start waited for.
- Point 12 is amended by [ADR-0129](0129-quarantining-files-transferred-from-guests.md): a drag's copy is quarantined.
- The Settings window's note is amended by [ADR-0155](0155-library-window-and-shared-engine.md) (2026-11-07): Sharing's Read Only no longer replaces
  the share. It sends `MachineSettingChange.shareReadOnly(name:readOnly:)`, which turns the named share's flag and keeps its folder, a running
  machine taking it at once, and a folder added under a name another had is another row.
- Amended by [ADR-0082](0082-workspaces-and-shares-on-virtualization.md) point 12 on 2026-11-09: osmatesd refuses a share to an agent sandbox, whoever asks.
- Point 6 is amended by [ADR-0159](0159-machine-libraries-on-any-volume.md) on 2026-11-09: every library is protected,
  each attached one and each where its volume was last attached.
- The consequence on WinFsp's exception is amended by [ADR-0164](0164-free-pro-and-team-editions.md) point 17 on
  2026-11-10: WinFsp ships under plain GPLv3 as an aggregate, with its source beside each release, and viofs'
  `virtiofs.exe`, which runs on WinFsp's DLL, with its exact source too.
- Point 7 is amended by [ADR-0168](0168-writable-shares-report-return-paths.md) on 2026-11-10: `osmatesd` reads a
  writable share's folder for the files the Mac runs, so macOS asks once for OSMates too, and names the writable
  shares that hold a git repository.
- Point 2 is amended on 2026-11-22 with the answer it left to measure: `FileSystemName` `NTFS` does not let a program
  in a share start through Run as administrator. Windows refuses it before the consent prompt, saying the volume has
  no recognized file system (Measurements). The guide's known issues tell the person to copy such a program to the
  machine's disk and run it from there. The `shares` step expects the refusal, and checks that the same program copied
  to the machine's disk is elevated after the prompt. Whether the cause is WinFsp's volume or `virtiofs.exe` is not
  known; the step prints `fsutil fsinfo volumeinfo` of the drive and whether the elevated copy could write the share.

Tests: `FUSEServerTests`, `VirtioFileSystemTests`, `FramebufferDropTests`, `PCISlotsTests`, `SharedFolderTests`, `MachineSettingChangeTests`, `WindowsAnswerFileTests`, `WindowsDriverTests`, `FileMachineStoreTests`, `HostFilesTests`, `GuestAgentClientTests`, `VirtualMachineRunnerTests`, `VirtualMachineRunnerDisplayTests`, `VirtualMachineSupervisorTests`, `JobQueueTests`, `ClipboardFilesTests`, `ClipboardSyncTests`, `MessageEnvelopeTests`, `VirtualMachineToolboxShareTests`, `takes_absolute_windows_paths_on_the_display`, `refuses_what_is_not_a_drop`, `names_the_effect_as_the_host_reads_it`, `a_drop_round_trips_and_its_reply_is_checked`, `takes_a_point_on_the_display`, `a_drag_round_trips_and_its_reply_is_checked`, `every_method_refuses_unknown_fields`, `drops_files_on_the_window_at_the_point`, `drops_files_in_an_explorer_window`, `drops_nothing_on_a_window_that_takes_no_files`, `takes_the_files_of_a_drag_at_the_pointer`, `IntegrationTests.HypervisorEngine`, `servesSharesThroughVirtioFS`, `osmates-agent tests`, `MachineSettingChangeTests.flipsOnlyTheReadOnlyFlagOfTheNamedShare`, `VirtualMachineSupervisorTests.flipsReadOnlyAndKeepsTheFolder`, `VirtualMachineRunnerTests.flipsReadOnlyWhileItRuns`, `MachineSettingsModelTests`, `readOnlySendsOnlyTheFlag`, `aRunningMachineTakesReadOnlyLive`, `anotherFolderUnderTheSameNameIsAnotherRow`, `takes_absolute_macos_paths_on_the_display`, `ready_takes_nothing`, `macos_refuses_a_windows_path_before_its_helper`, `helper::macos::drags::tests`, `a_drop_crosses_to_the_helpers_window_and_back`, `a_take_answers_its_files_before_its_window_goes`, `a_locked_screen_takes_no_drop_or_drag`, `drag_calls_refuse_unknown_fields`, `makes_a_class_at_run_time`, `dropsInAMacOSGuestAtTheHostsPress`, `aMacOSDropWithoutItsWindowPressesNothing`, `aMacOSDropTellsWhyItsHelperRefusedIt`, `aLockedMacOSGuestSaysSoForADragOut`, `dragsOutOfAMacOSGuestOnceItsWindowWaits`, `copiesAFileDraggedOutOfAMacOSGuest`, `takesAMacOSGuestsDraggedFiles`, `refusesMacOSDraggedFilesThatAreNoPaths`, `waitsForTheHelpersWindow`, `FileDragMachineViewTests`.
