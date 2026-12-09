---
status: accepted
date: 2026-10-08
---

# ADR-0032: Agent protocol 2: processes that outlive requests, bytes beside the JSON, checked transfers

- Supersedes the protocol of ADR-0016; the channels of ADR-0016, ADR-0019 and ADR-0028 stay.

## Context

Protocol 1 had one `exec` that ran a program to its end and kept at most 256 KiB of its output, and files moved
as base64 in JSON. A program could not run in the background, take input as it went or write a lot. In Windows a
copy into the guest ran at 4 MB/s, and often stopped.

## Decision

1. **Version.** The agent serves version 2 only. Nothing was released with version 1.
2. **Frame.** A message is two big-endian 32-bit lengths, a JSON-RPC object and bytes, each at most 1 MiB. The
   bytes of a file or a stream travel as they are, beside the JSON. Base64 inside the JSON cost a third more room
   and time on both ends.
3. **Processes.** `process/start` returns an id. The program runs in its own process group (a job object in
   Windows), as root or a named account.
   - Output: the agent keeps up to 4 MiB of each stream. A program that writes faster than the host reads blocks.
     `process/output` reads at an absolute offset, at most 512 KiB, waiting up to 10 seconds; reading at an offset
     lets go of what came before it. An offset already let go answers `-32005` with the first one left.
   - Input: `process/input` takes what fits in a 1 MiB queue, waits up to `waitMs` for room and answers how much
     it took. `close` ends the input once all of it is taken.
   - `process/wait` waits up to 10 seconds. `process/signal` sends interrupt, terminate or kill.
     `process/release` kills what still runs and forgets the process.
   - The agent keeps at most 64 processes, kills one after its timeout (at most an hour), and forgets one nobody
     has asked about for 10 minutes.
4. **Files.** `file/read` and `file/write` move chunks of at most 512 KiB at offsets, four at a time. `file/stat`
   tells a file from a folder. `file/digest` is the SHA-256 of a file. The agent for Windows is built with the
   CPU's SHA-2 instructions, which every Mac with Apple silicon gives its guests and Rust cannot detect there.
5. **Disks.** `disk/flush` writes what the guest's file systems keep in memory to its disks: `sync` in Linux,
   `sync_volume_np` on every local writable volume in macOS, `FlushFileBuffers` on every fixed volume in Windows.
   The worker calls it before a snapshot without memory and before cloning a running machine. A snapshot taken
   without it is marked crash-consistent and says so.
6. **Screen.** `session/state` and `clipboard/set` are in ADR-0034 and ADR-0035.
7. **Errors.** `-32004` no such process, `-32005` output let go, `-32006` input closed, `-32007` not available in
   this system. At most 64 requests are in progress on a connection.
8. **Client.** Every request has a deadline. A reply to a request the host gave up on, by a deadline or a
   cancelled task, is dropped. Any other message that answers no request closes the connection, and so do 64
   requests left unanswered, a chunk of a file that is short without being its end, and bytes with an answer that
   has none.
9. **Transfers.** `FileTransfers` copies a file in chunks and compares the SHA-256 of both ends. A folder goes as
   a tar stream through a process: the guest's `tar`, and `bsdtar` on the host without macOS metadata. They run
   as jobs with progress (ADR-0031): `vm_push`, `vm_pull`, `osmates vm copy`.
10. **Windows' link.** Two faults of the engine's USB controller and serial port held it back (ADR-0020,
    ADR-0028):
    - Windows cancels a read by stopping the endpoint, then waits two seconds for a Transfer Event that tells
      where it stopped. The controller now sends one for every Stop Endpoint (xHCI 4.6.9): Stopped for a TD its
      device had, Stopped - Length Invalid for one not started or an empty ring.
    - The port took bytes from the front of a 1 MiB buffer by moving the rest. It now keeps them as a queue.

## Consequences

- A program can run for hours, take a gigabyte of input and write a gigabyte back. 1 GiB through `cat` takes 12
  seconds in Debian and in macOS, and 21 seconds through PowerShell in Windows, with equal hashes.
- 1 GiB copies into Windows at about 90 MB/s and out at 93 MB/s, into macOS at 400 MB/s. Windows reads its
  serial port 4 KiB at a time, which is what bounds it; a just-installed Windows, still busy, takes half of that.
- The fix to Stop Endpoint also ends a two-second wait at every other transfer Windows cancels.
- A machine's agent and the host must be of one build's protocol. Linux and macOS guests get the app's agent from
  the seed and the shared folder; a Windows guest keeps the one Setup installed until it is updated by hand.
- A snapshot of a running machine without memory has what the guest had written only when its agent answers.

## Amendments

- `hello` and the consequence that a guest keeps its agent until it is updated by hand are amended by
  [ADR-0040](0040-guest-agent-updates-itself.md): `hello` supports agent updates, and the host updates a guest automatically.
- Points 3 and 7 are amended by [ADR-0041](0041-programs-on-the-users-desktop.md): process requests accept `desktop` and `architecture`, and a
  locked or signed-out desktop answers `-32008`.
- Points 6 and 7 are amended by [ADR-0045](0045-clipboard.md): clipboard requests carry text, images and files, with bounded
  transfers and checked replies.
- Point 5 is amended by [ADR-0043](0043-shared-folders.md): Windows' `disk/flush` writes the volumes on a disk.
- `power/off` is added by [ADR-0049](0049-shut-down-through-the-guest-agent.md).
- [ADR-0058](0058-windows-accessibility-tree.md) adds `accessibility/tree` and `accessibility/act`, `-32010` for a stale ref and `-32008` for a User
  Account Control prompt.
- [ADR-0062](0062-share-reads-that-viofs-fails.md) adds to point 4: the Windows agent reads again a read that fails with `ERROR_SWAPERROR`, three
  reads in all.
- Points 3, 7 and 8 are amended by [ADR-0071](0071-guest-programs-outlive-a-silent-agent.md): `process/start` takes the host's id and `again` and
  answers the PID, `process/input` takes an offset and answers `taken`, an ended program is kept 70
  minutes, and the host checks the id and `taken`.
- [ADR-0078](0078-network-start-and-readiness.md) adds `network/check` and the guest's `time` in `guest/info`.
- [ADR-0079](0079-snapshots-and-machine-settings.md) point 13 adds `usb/controllers`, a Linux guest's USB controllers with the driver bound to each,
  which the other agents answer with `-32007`, and amends point 5: after `sync`, Linux's
  `disk/flush` freezes and thaws each writable file system on a device, which writes its journal out.
- [ADR-0081](0081-macos-accessibility-tree.md) adds to point 7 `-32011`, macOS has not allowed OSMates Agent to use accessibility
  features, with `data {permission: "accessibility"}`.
- [ADR-0082](0082-workspaces-and-shares-on-virtualization.md) adds `share/mount`, `share/replay` and the program `osmates-agent workspace changes`.
- [ADR-0084](0084-port-forwards-through-the-guest-agent.md) adds `tunnel/open`, `tunnel/send`, `tunnel/read` and `tunnel/close`, `-32012` for a connect
  that failed and `-32013` for no such tunnel.
- [ADR-0102](0102-guest-content-is-marked-and-bounded.md) adds to point 2: the host cuts `guest/info`'s host name, system and kernel at 256 bytes and
  an interface's name at 64, keeps 64 addresses that are IP literals in its own spelling, as it does a name
  server of `network/check`, and escapes and cuts an error's message at 1,024 bytes; the agent is not changed.
- [ADR-0115](0115-windows-installation-media-and-regional-settings.md) adds `keyboard/layout`, which the Windows agent answers with the layout typed keys go through.
- Point 9 is amended by [ADR-0129](0129-quarantining-files-transferred-from-guests.md): the host's bsdtar unpacks without macOS metadata too, apart, and what
  it unpacks is quarantined before it moves in.
- [ADR-0131](0131-guest-initiated-snapshots-reverts-and-restarts.md) adds `host/next`, `host/answer` and `host/notice`; the host still sends every request, and one
  `host/next` is held on Linux and macOS too.
- [ADR-0134](0134-optional-rosetta-for-linux-programs.md) adds `rosetta/register`, with which the Linux agent mounts Rosetta's share and registers it with
  binfmt_misc, `again` after a restore; the Windows and macOS agents answer it with `-32007`.
- [ADR-0145](0145-windows-login-waits-for-password-focus.md) adds `login/focus`, which Linux and macOS answer with `-32007`, and which answers
  `-32003` while another runs.
- [ADR-0160](0160-proxy-credentials.md) adds `trust/set`, whose bytes are the credential authority's certificate, at most
  16 KiB, or none to remove it; a Linux guest without a trust tool answers `-32007`, and a macOS approval with no one
  at the screen `-32008`.
- [ADR-0032](0032-agent-protocol-2.md): Point 9 is amended on 2026-11-02, after checking libarchive's writer: the host's bsdtar
  packs with `--no-read-sparse` too, so a file with holes goes whole, its holes as zeros. By default bsdtar reads
  holes and writes GNU's pax sparse 1.0 format, `GNU.sparse.*` records and the entry renamed `GNUSparseFile.0/<name>` with
  its map at the start of the data, which the Windows agent's `archive extract` does not read. Measured with
  bsdtar 3.5.3 (libarchive 3.7.4) on macOS 27.0.1: a 1 MiB file of holes went as a 512-byte entry holding
  only the map.
- [ADR-0172](0172-firmware-updates-between-bitlocker-suspend-and-resume.md) adds `bitlocker/status`, `bitlocker/suspend` and `bitlocker/resume`, which the Windows
  agent answers through WMI's `Win32_EncryptableVolume` and the other agents with `-32007`.
- [ADR-0174](0174-remote-view-and-control.md) adds `capture/open`, which the Linux agent answers inline on a vsock
  connection with nothing else in flight; from its answer the connection carries capture messages for the rest of its
  life. The macOS and Windows agents answer -32601.
- [ADR-0175](0175-accelerated-linux-input-through-the-agent.md) adds `input/open`, which the Linux agent answers
  inline on a vsock connection with nothing else in flight, one connection at a time; from its answer the connection
  carries 8-byte Linux input events to the agent's keyboard and tablet and the keyboard's lights back for the rest of
  its life. The macOS and Windows agents answer -32601.
- [ADR-0015](0015-linux-machines-from-cloud-images.md) adds `dns/open` on 2026-11-11, which the Linux agent answers
  inline on a vsock connection with nothing else in flight, one connection at a time, and with -32007 when
  systemd-resolved is not active; from its answer the connection carries DNS frames for the rest of its life. The
  macOS and Windows agents answer -32601.
- [ADR-0202](0202-app-window-spike.md) adds `windows/watch` on 2026-11-13, which the Windows agent answers from its
  resident session helper with one app's top-level windows, long-polled on WinEvent hooks, and the Linux and macOS
  agents with -32007. Only a Debug worker's app window spike asks.
- [ADR-0193](0193-accelerated-gpu-on-the-engine.md) adds `device/drivers` and `device/install` on 2026-12-07, which
  the Windows agent answers through the configuration manager and SetupAPI, and the Linux and macOS agents with
  -32007. `device/drivers` {id} gives the PCI device instances, present or not, that have the ID among their hardware
  and compatible IDs, at most 64 in order of the instance: `instance`, `present`, the driver's published `inf` and
  `version`, and a present device's `problem`. `device/install` {inf, id} installs the INF's driver on the present
  devices of the ID with `UpdateDriverForPlugAndPlayDevices` and `INSTALLFLAG_FORCE`, and answers `restart`, true
  when Windows finishes at its next restart. The host closes the connection on an answer out of that shape.
- [ADR-0248](0248-windows-3d-saves-memory-with-the-gpu-stopped.md) adds `device/stop` and `device/start` on
  2026-12-09, which the Windows agent answers through the configuration manager, and the Linux and macOS agents with
  -32007. `device/stop` {id} disables each started, present device that has the ID among its hardware and compatible
  IDs with `CM_Disable_DevNode` without `CM_DISABLE_PERSIST`, so Windows starts it again at its next restart.
  `device/start` {id} enables each present device of the ID whose problem is `CM_PROB_DISABLED` and whose
  configuration flags lack `CONFIGFLAG_DISABLED`. Both answer `instances`, the instances they changed, at most 64 in
  order, and fail on the first device the configuration manager refuses; the host closes the connection on an
  answer out of that shape.
- [ADR-0249](0249-windows-apps-in-mac-windows.md) on 2026-12-09: `windows/watch` lists every window of the person's desktop for the apps-only view, and the
  Windows agent adds `windows/arrange`, `windows/act`, `apps/list`, `apps/icon` (with its pixels beside the JSON) and
  `apps/open`; the Linux and macOS agents answer them with -32007.
