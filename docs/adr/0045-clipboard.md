---
status: proposed
date: 2026-10-10
---

# ADR-0045: Guest clipboard transfers, empty text and clear

## Context

What the systems document, and this change relies on:

- Windows keeps a clipboard per window station. The agent, a LocalSystem service, runs in session 0's, so only a
  program in the user's session sees the user's clipboard. The session helper of ADR-0041 is one.
- A window registered with `AddClipboardFormatListener` is told when the clipboard changes. A message-only window
  (`HWND_MESSAGE`) takes messages without being shown. `GetClipboardSequenceNumber` is not for polling, and with
  delayed rendering it does not move until a format is rendered. OLE sources offer every format that way, and while a
  program has the clipboard open no other can change it.
- `OpenClipboard` with no window makes `SetClipboardData` fail.
- A handle opened without `FILE_FLAG_OVERLAPPED` serializes its reads and writes. `MsgWaitForMultipleObjectsEx`
  waits for handles and window messages together.
- Text is `CF_UNICODETEXT`, and Windows text ends its lines with CR-LF. Windows makes `CF_DIB`, `CF_DIBV5` and
  `CF_BITMAP` out of each other, and `CF_BITMAP` is device-dependent. Chromium puts a registered `PNG` format before
  `CF_DIBV5` because Word reads `CF_DIBV5` badly. `AlphaBlend` takes premultiplied alpha, and Windows does not say
  whether a `CF_DIBV5`'s alpha is.
- Files are `CF_HDROP`: a `DROPFILES` and the full paths, each ending in a null, with one more null at the end.
  `Preferred DropEffect` says whether the source cut or copied.
- Three registered formats keep an item out of the clipboard history and the cloud clipboard:
  `ExcludeClipboardContentFromMonitorProcessing` out of both, and `CanIncludeInClipboardHistory` and
  `CanUploadToCloudClipboard`, as a DWORD 0, out of one each.
- An app that renders late answers `WM_RENDERFORMAT` while `GetClipboardData` waits for it.
- A reparse tag with the name-surrogate bit, such as a junction, a symbolic link or a mount point, names another
  entity. The tags of Cloud Files, which OneDrive uses, do not have it.
- Windows 10 1803 and later carry `tar.exe`, which is bsdtar. It names entries in the ANSI code page: on windev
  (Windows 11 24H2, bsdtar 3.8.8, code page 1252) it skips an entry named with an emoji or a Vietnamese letter as
  "empty or unreadable", and writes `Báo cáo.txt`, which the Mac gave decomposed, composed.
- On windev, while the screen is locked, `OpenClipboard` in the user's session fails with `ERROR_ACCESS_DENIED`, the
  error it gives while another program has the clipboard open. `WTSQuerySessionInformationW` with `WTSSessionInfoEx`
  tells whether the console session is locked.
- A program that sets the clipboard through OLE and then flushes it, as .NET's `SetDataObject` with copy does, opens
  the clipboard again, and fails while another program has it open. On windev 8 of 10 such copies failed while the
  helper read each change at once, and 1 of 10 without it.
- macOS 15.4 added `accessBehavior` and the detect methods, and an alert before an app reads the general pasteboard
  programmatically, as a developer preview behind a per-app default (`EnablePasteboardPrivacyDeveloperPreview`). The
  SDK of macOS 27 documents `.default` as asking on programmatic access, and access that is user originated and
  paste related as allowed without an alert. It does not say from which release the alert is on by default. An app
  appears in System Settings, where the user can allow it always, only after its first alert.
- `prepareForNewContents(with: .currentHostOnly)` keeps what an app writes off the user's other devices.
  `changeCount` grows at each new provider, and `clearContents()` returns it.
- Password managers on the Mac mark what they copy with `org.nspasteboard.ConcealedType` (nspasteboard.org).

Before this change the host could only put text on a guest's clipboard, for a paste (ADR-0035). The Windows helper
served that one request and exited (ADR-0041). Nothing reported a change in the guest, and nothing reached the Mac.
The window of a Windows machine shows the guest but takes no keys or clicks. Input reaches the guest only as input
actions from MCP and the CLI, until the window captures the keyboard and the pointer. The agent's channel carries frames
of at most 1 MiB and only answers requests (ADR-0032). The guest is untrusted. An agent may drive a machine while the
person copies passwords and tokens on the same Mac.

## Decision

1. **Setting.** Each machine has `clipboard`: `off`, `to-guest` (Mac to guest), `to-mac` (guest to Mac) or `both`.
   - Only a Windows or Linux guest may have a value other than `off`, until macOS supports it.
   - A Windows or Linux machine made with the CLI or the app gets `both`, unless `--clipboard` says otherwise.
     Machines made or cloned by MCP tools and throwaway runs get `off`, and so does a spec file that leaves it out. A
     clone made with the CLI keeps its source's setting. This amends ADR-0033, points 3 and 7.
   - No MCP tool changes it, and `vm_info` shows it. `osmates vm set <vm> --clipboard` and the machine's window
     change it, on a running machine at once. `osmatesd` checks the change, the worker applies it, then `osmatesd`
     records it, so a change the worker refuses is not recorded. The window asks `osmatesd` the same way, so there
     is one writer. This path, `MachineSettingChange`, is the one every setting that changes live takes. A machine
     from a spec file changes while it runs only.
   - It covers only the Mac's pasteboard. What the host's tools put on or read from the guest's own clipboard
     (point 9) works whatever it says, as the paste of ADR-0035 does.
2. **When it crosses.** The machine's worker carries:
   - Mac to guest, only on Edit > Paste (⌘V) in the machine's window, a user paste that the SDK documents as allowed
     without asking. The worker reads the pasteboard inside that action, before anything waits, puts its content on the
     guest's clipboard and presses the guest's paste shortcut, as ADR-0035 does. It keeps the machine's input turn from
     its first look at the guest's clipboard to the shortcut, so an agent's input does not land between. When the
     pasteboard's change count is the one the guest's content came with or went with, and the guest still keeps that
     content by its sequence and origin, it only presses the shortcut. It never reads the pasteboard otherwise. A read
     when the window comes to the front would raise an alert every time, and only such an alert lists the worker in
     System Settings. A TIFF's size comes from its header, and one within the limits is encoded as a PNG off the main
     thread.
   - Guest to Mac, what changes in the guest while the window is key: text and images at once, and files when the
     window stops being key. What the guest held when the window became key, and a change made while it is not key,
     stay in the guest.
   - Never a change the host or the Mac made. The helper marks those with a registered format, `OSMates Clipboard
     Origin`, and only guest content goes to the Mac. The agent gives each part's SHA-256 with the clipboard's state,
     and parts equal to the last ones carried that way are not read or carried again while the pasteboard's change
     count is the one their write left, as when another program in the guest renders what it copied. The change
     count tells nothing of the content.
   - The machine's view takes no keys, so ⌘V reaches the menu. When the window captures the keyboard, ⌘V stays with the
     menu while the setting carries to the guest, unless the agent answered `-32007` to the clipboard, as a Linux agent
     without its tools does: ⌘V is then the guest's again. While the window keeps the keyboard, ⌘Q and
     ⌘H typed there are the guest's; released, they reach the worker's menu
     ([ADR-0091](0091-quitting-a-machine-asks-first.md)).
3. **Formats.**
   - Text: `CF_UNICODETEXT` and the pasteboard's plain text, with line ends turned into the destination's: CR-LF in
     Windows, LF on the Mac. In Windows text ends at its first null. Linux text crosses as it is.
   - Linux carries text only (point 12). The host leaves a Mac image or files out with that reason before it asks the
     agent, and takes no image or files from a Linux guest, so the agent's `-32007` for them never ends the channel.
   - Images to the guest: a `PNG` that the Mac encodes from the image's pixels, then `CF_DIBV5`, bottom-up, 32 bits,
     sRGB, premultiplied. Images to the Mac: the guest's DIB only, never its PNG, so the Mac parses no image file
     from the guest; PNG and TIFF on the Mac. The agent's messages carry 32-bit BGRA, top-down and premultiplied. The
     helper turns a 32-bit `CF_DIBV5` with an alpha mask into it with bounds checks, and draws any other DIB into a
     32-bit DIB section, opaque. A pixel whose color is above its alpha means the alpha is not premultiplied, or is
     not alpha at all, and the image is then taken as opaque, as Chromium does. `GuestAgentClient` turns BGRA into
     PNG and back with ImageIO.
   - Files: `CF_HDROP` with `Preferred DropEffect` copy in Windows, file URLs on the Mac. A cut in the guest is
     carried as a copy, and the originals stay.
   - With files on the clipboard, the text and image that describe them are not carried. Rich text, HTML and other
     formats are not carried.
4. **Limits.** At most 16 MiB of text as UTF-8, with the destination's line ends. An image of at most 16384 pixels a
   side and 128 MiB of pixels, whose PNG to the guest is left out above 64 MiB. At most 1000 items and 1 GiB of files,
   which are measured before anything is copied. A part over its limit is not carried, and the parts that fit are.
   When none fits, the destination's clipboard is emptied rather than left holding an older item. The channel's
   state says what was left out and that `vm copy` moves it.
5. **Files.** They are copied as one tar stream. To the guest, `bsdtar` on the Mac packs them under a new folder,
   without extended attributes, and the agent's own `osmates-agent archive extract`, started on the desktop as the
   user at the screen (ADR-0041), unpacks them into the user's `%TEMP%\OSMates Clipboard`, by its long path.
   `CF_HDROP` then names what it unpacked. To the Mac, `osmates-agent archive create` on the desktop packs them and
   `bsdtar` unpacks them into `$TMPDIR/OSMates Clipboard/<machine id>/<n>`. The archive is ustar with pax records for
   names that are not ASCII or are long, as bsdtar writes them, and the agent takes names in Windows' wide form, which
   Windows' tar does not. In `process/start`, the program `osmates-agent` is the agent's own executable.
   - The guest's files are read and written with the user's rights, never with LocalSystem's. The helper's walk
     does not go into junctions, symbolic links or mount points, and takes OneDrive's files as files. It names paths
     past `MAX_PATH` in their `\\?\` form, and a walk that cannot list an item gives the count so far and no
     digest, which the host leaves out with that reason. The agent's archive leaves those links out too, and
     unpacks only files and folders, inside its folder and never over an entry. The Mac does not take what the
     guest sends past the files' size and their headers, and puts nothing on the pasteboard unless each listed name
     is a file or a folder holding only files and folders: no symbolic link, hard link, device, pipe or socket.
   - The agent's archive composes names (NFC), as a Mac may give them decomposed, and turns `: * ? " < > |` into
     `_`, as Windows' tar does, so `CF_HDROP` names the files that way. A Mac name
     Windows cannot represent, with a backslash or a control character, a dot or a space at its end, or a device name such
     as `CON` or `LPT1`, is left out with its reason, and so are two names that differ only in case. Inside a folder
     the agent leaves such names to Windows: Windows 11 takes `CON` or `LPT1` there as a name, and `NUL` as its
     device, which the agent refuses.
   - While files are copied, the destination's clipboard is empty, and the copy's progress shows in the window's
     toolbar. A copy to the Mac goes on the pasteboard only while the setting still carries to the Mac and nobody
     copied on the Mac since it began; otherwise its folder goes. The helper deletes the guest's older folders when it
     sets new files. The worker deletes the Mac's at the next copy and when the machine starts.
   - Files in a share are copied too. Shared-folder drag and drop brings the mapping of share paths to both.
6. **Marks.** What the host puts in Windows carries `CanUploadToCloudClipboard` 0, and
   `ExcludeClipboardContentFromMonitorProcessing` when the Mac had it concealed. What the guest gives the Mac is
   written for this Mac only, and concealed when Windows kept it out of its history or its monitors, or when a Linux
   copy offers a password manager's mark (point 12).
7. **Agent protocol** (Windows and Linux text; the frame of ADR-0032):
   - `clipboard/watch` `{after, waitMs}` waits up to 10 seconds for a sequence other than `after`, and answers the
     current one: `sequence`, under 2^53, `origin` (`guest`, `host` or `mac`), `concealed`, `user`, `folder` (the
     user's staging folder), and the parts: `text` `{bytes, sha256}`, `image` `{width, height, sha256}`, `files`
     `{count, bytes, digest}`. A part over the limits has no digest.
   - `clipboard/read` `{sequence, part, offset, length}` answers at most 512 KiB of `text` (UTF-8), `image` (BGRA) or
     `files` (paths, one a line), with the part's `total` and SHA-256. The host keeps four in flight.
   - `clipboard/write` `{stage, offset, total}` puts its bytes at `offset` in the connection's buffer of `total`
     bytes, at most 208 MiB. A new `stage` replaces the old, writes may arrive in any order, four in flight, and
     overlapping ones are refused. The buffer goes with its connection.
   - `clipboard/set` `{stage, text, png, image, files, origin, concealed}` puts on the clipboard what it names:
     ranges of a buffer with no gaps, and at most 1000 absolute paths. It answers the new `sequence`, and replaces
     `clipboard/set` `{text}`.
   - `process/start` takes `osmates-agent` as the program for the agent's own executable, whose `archive` packs and
     unpacks the clipboard's files (point 5).
   - `-32009`: the clipboard changed since `sequence`. `-32008` when nobody is signed in at the screen, as in
     ADR-0041, and while the screen is locked, with `data` `{user, locked: true}`. The agent reads the console
     session's lock before it asks the helper, and again when the helper fails, so a lock is never a system error.
     This amends ADR-0032, points 6 and 7, and ADR-0041, point 9.
   - `-32008` with `locked` is `ServiceError.guestScreenLocked(user:)`, which says to unlock the screen with `vm
     sign-in`; without a user it closes the connection. This amends ADR-0041, point 12.
   - `GuestAgentClient` checks every answer against its request and point 4, and the bytes of a part against its
     SHA-256. One that does not fit closes the connection, as any answer that breaks the protocol does. A state over
     the limits is an answer, not a fault. It runs one buffer transfer and set at a time on a connection.
8. **Resident session helper** (Windows). The agent keeps one helper per console session, `session <pipe>
   resident`, for requests that need the session for a while. The clipboard is the first, and UIA uses it too.
   - It runs one thread with a message-only window. The window has a clipboard format listener, and is the
     clipboard's provider when the helper sets it. The thread waits on the pipe, opened for overlapped I/O, and on the
     window's messages at once. Requests carry ids, a request's bytes beyond one frame follow it in frames of their
     own, and a watch is held until the clipboard changes or its time is up, while other requests go on.
   - Its `sequence` is a generation: a new one at each change that the helper did not cause by reading. Each helper
     starts at a random one, so no two helpers or runs of the agent give one sequence to different content, and the
     host compares the origin too. It reads every part while it has the clipboard open, with at most 2 seconds of
     retries to open it, records the sequence number before it closes it, and keeps the parts for the chunks. After
     its own set it records the number once it has closed the clipboard, which adds the formats Windows synthesizes,
     unless another program owns the clipboard by then, and describes what it set from the bytes it set, without
     opening the clipboard again. On windev the paste shortcut reached the guest within a millisecond of a set, and
     Notepad pastes nothing when it finds the clipboard open.
   - A watch hears of a change once the clipboard has been still for 300 ms, so a program that flushes what it set
     does not find the clipboard open.
   - It ends when its pipe closes, as when the service stops or updates (ADR-0040), when its session ends, and after
     60 seconds with no request and no watch held. It then cancels its read of the pipe and waits for the kernel to
     finish with it, and serves a request that came in meanwhile instead. The agent ends it when another user is at
     the screen, and starts another when asked again.
   - An exchange has ADR-0041's 10 seconds plus one second per 16 MiB of the call's bytes, so a full buffer of 208
     MiB gets 23, and a watch its own time on top. Past them the agent ends the helper, also when an app that
     renders late delays a read.

   This amends ADR-0041, point 4, and its consequence that the session helper runs for one exchange: a helper for
   `start`, or for ADR-0044's `display`, still serves one request and exits.
9. **Agents and the CLI.**
   - `vm_read_clipboard`, in the read-only profile, gives the guest's clipboard: text up to 1 MiB, cut at a
     character, with its length when longer; an image, scaled as `screen_capture` scales one, as a PNG unless
     `format` says JPEG; or file paths. `vm_write_clipboard`, in the operator profile, puts text or a PNG on it.
     Neither touches the Mac's pasteboard. Both join the guest group of ADR-0036, point 1, which makes 30 tools with
     ADR-0044's `vm_resize`.
   - What came from the Mac or is concealed is withheld from `vm_read_clipboard` and `osmates vm clipboard read`
     alike: the worker answers its state without sizes or digests, and refuses its parts.
   - `osmates vm clipboard read <vm> [--image file.png | --files folder]` and `write <vm> [--text t | --image
     file.png | --files paths...]`, with standard input otherwise, use the guest's clipboard. Files run as a job, as
     `vm copy` does, which amends ADR-0031, points 1 and 8. `vm set`, `vm create` and `vm clone` take `--clipboard`.
   - `vm info` and `vm_info` show the setting, the channel's state and the last carry.
   - Requests through `osmatesd` move at most 512 KiB at a time, as files do, and each chunk carries the guest's
     digest of its part, so the chunks of one read are of one part.
10. **The machine's window.** A Windows or Linux machine's toolbar has a Clipboard menu with the four settings and the
    channel's state: waiting for the agent, ready with the guest's user, waiting for someone to sign in, waiting for
    the user to unlock the screen, copying and how far, not available, failed, and what the last carry left out. While
    the screen is locked nothing is watched; the heartbeat or a refused request tells the lock, and the heartbeat
    the unlock. Edit > Paste (⌘V) is on while the setting carries to the guest and the channel is ready.
11. **Host.** `ClipboardSync`, a use case in the worker beside `VirtualMachineRunner`, decides what crosses. It writes
    through a new port, `HostPasteboard` (`SystemPasteboard` in OSMatesPlatform), which writes, clears and reads
    the change count, never the content. The paste action reads the content. `ClipboardFiles` works over a
    `GuestClipboard`, which is the agent in the worker (`AgentGuestClipboard`) and the service in `osmatesd`
    (`ServiceGuestClipboard`, over `GuestClipboardTransfer`).
    The tar streams through a guest process move from `FileTransfers` into `GuestArchiveStream`, which both use.
12. **Linux and macOS.** Updated 2026-11-08: Linux implements the same watch, read, write and set methods for
    plain UTF-8 text. The active local graphical session on logind seat0 supplies the user and environment. A locked
    session returns `-32008` with the user and lock state. Wayland uses
    `wl-paste --no-newline --type text/plain` and `wl-copy --type text/plain`; X11 uses
    `xclip -selection clipboard` with the `UTF8_STRING` target. Each tool runs as that user with the session's
    environment. A missing executable returns `-32007` and names `wl-paste`, `wl-copy` or `xclip`. Images and files
    return `-32007`. Debian's desktop template installs `xclip`.
    - Watch polls text while a request is pending. A changed value or session advances a sequence below 2^53;
      reads check that sequence and return chunks with the text's SHA-256. Text is bounded at 16 MiB. A larger
      value is reported with a lower bound on its size and no digest, and cannot be read.
    - A set records its origin and concealed flag in the agent. An unchanged read keeps those marks, so the agent
      does not echo a host write. These tools expose no portable change counter or origin format: copying identical
      text again cannot be distinguished, and marks last only for this agent and session.
    - Updated 2026-11-09: a changed guest copy is concealed when it offers `x-kde-passwordManagerHint`, KDE's mark
      that password managers such as KeePassXC set beside a password, as `wl-paste --list-types` or xclip's
      `TARGETS` lists it. The list is read after the text, and the text again after the list; a list that fails or
      a text that changed between the reads conceals the copy too. What the host sets carries no such mark, since
      `wl-copy` and `xclip` offer one type.
    - Tool reads and writes have deadlines, including pipe transfer. A clear uses `wl-copy --clear` on Wayland
      and an empty selection on X11. A present text range with zero bytes publishes empty text, even without a
      stage; an absent text field clears the clipboard. Reads capture at most 4 KiB of diagnostics in the C locale.
      Exit status 1 means no text only with a known absence diagnostic and no output bytes. Other failures return
      an error and keep the cached text, sequence, origin and concealed flag. No additional guest daemon or protocol
      is introduced.
    - Updated 2026-11-09: the host shares a Linux machine's clipboard with the Mac under points 1 to 4 and 10, as
      Windows'. Mac to guest is the person's ⌘V; guest to Mac is what changes while the window is key, read by
      `clipboard/watch`. An agent of another build is replaced by the host's (ADR-0040); one that lacks
      `wl-paste`, `wl-copy` or `xclip` answers `-32007`, and the channel says it is not available.
    - Updated 2026-11-10: macOS implements watch, read, write and set as Windows does, through the session helper
      of [ADR-0081](0081-macos-accessibility-tree.md), the LaunchAgent in the user's Aqua session. The daemon sends a
      call and its stage's bytes to the helper of the user at the screen: `-32008` with nobody signed in, `-32000`
      when that helper has not connected within 5 seconds.
    - The helper keeps NSPasteboard's general pasteboard on a thread of its own, at user-initiated QoS, and serves
      the clipboard's calls there one at a time, in the order they came, so its socket keeps answering `state` and
      AX. It loads AppKit with `dlopen` before it says hello and calls it through the Objective-C runtime's C
      functions (`objc_getClass`, `sel_registerName`, `objc_msgSend` cast to each method's signature), in `objc.rs`
      beside `cf.rs`, with each method's work inside an `NSAutoreleasePool`. The `objc2` crate was tried and dropped:
      its package, and `objc2-encode`'s, has no license file, so the build stops
      ([ADR-0087](0087-open-source-notices-and-sbom.md) point 4), as ADR-0081 found for `objc2-core-foundation`. The
      methods it uses report failure by their result; an Objective-C exception would end the helper, which launchd
      starts again within a second, and fail the call it owed. ImageIO and CoreGraphics load with `dlopen` too.
    - `changeCount` tells a change without reading the content. The helper polls it every 100 ms while a watch
      waits, and the watch hears of the change once the count has been still for 300 ms, as a program clears the
      pasteboard and then writes it. Its sequence is a generation that starts at random, as Windows' does.
    - The types come first: `org.nspasteboard.ConcealedType` marks the content concealed, and
      `com.osmates.clipboard.from-host` or `com.osmates.clipboard.from-mac` names its origin, so neither needs data
      read. Files are the items' `public.file-url`, text `public.utf8-plain-text`, and an image `public.png`, else
      `public.tiff`, measured from its header before ImageIO draws it as 32-bit BGRA, premultiplied. With files, the
      text and image are not read.
    - A set clears with `prepareForNewContents(with: .currentHostOnly)`, so what the host puts stays off the
      user's other devices. One item holds the text, the image as a PNG, the first file's URL, the origin type and,
      when concealed, `org.nspasteboard.ConcealedType`; each other file has an item of its own. ImageIO makes the
      PNG from the pixels when the host left it out. The helper answers once `writeObjects` took the items, and
      describes the set from its own bytes.
    - On a locked screen, by AX's rule (ADR-0081 point 8), a set answers `-32008` locked and writes nothing, so no
      paste shortcut reaches the lock screen. Watch and read go on.
    - A paste starts no process in the guest. The daemon waits 50 seconds for a set, inside the host's 60, and logs
      one that took a second or more. Before, the agent ran `launchctl asuser`, `sudo -u` and `pbcopy` for each set
      and gave the three 10 seconds, which ran out while the Mac swapped.
    - Files unpack into the user's `$TMPDIR/OSMates Clipboard` through the agent's own archive on the desktop
      (ADR-0041), which keeps a Mac's names as they are. The Mac's bsdtar packs no extended attribute, so the Mac's
      quarantine does not reach the guest, and the archive writes none. The helper's walk follows no link, and a
      path that holds a line end gives no digest.
    - macOS asks the person before a program reads the general pasteboard programmatically (`accessBehavior`, from
      macOS 15.4). A guest that asks shows that alert for OSMates Agent at the helper's first read, and reads without
      asking once the person allows it in System Settings. A set asks nothing.
    - The setting may be other than off: a macOS machine made with the CLI or the app gets `both`, as point 1 says
      for Windows and Linux.

## Consequences

- Text, images and files cross both ways between the Mac and a Windows guest, and plain text with a Linux guest, in
  the window the person is using: to the guest on ⌘V, to the Mac while the window is in front. An agent's machine
  shares nothing with the Mac until the person turns it on.
- The worker reads the pasteboard only inside the person's paste, which the SDK documents as allowed without an
  alert, and copies do not reach the guest when its window comes to the front. Whether macOS takes Edit > Paste as
  such a paste on a Mac that alerts still needs checking. The window may add a read when the window comes to the
  front, with the person allowing OSMates in System Settings.
- Before window input is implemented, a person cannot copy in the guest through the window. Changes there come from guest programs and
  agents, and with `to-mac` they reach the Mac while the window is in front. A guest program cannot read the Mac's
  pasteboard, and cannot replace it while the person works elsewhere.
- What the person pastes into the guest is guest data from then on. Agents' tools withhold it while it is still on
  the guest's clipboard, but a program in the guest, or an operator agent through `vm_exec`, can read it. A profile
  is a filter until permissions and approvals are enforced.
- Files cost a copy and a temporary folder at each end, at most 1 GiB. Before shared-folder support, files in shares are copied too.
- What the guest gives the Mac is written whole before anyone pastes, so it stays after the worker exits.
- Every change in the guest while the window is in front is read in full by the helper, which renders what other
  programs offer late.
- The session helper runs as the user while the clipboard is used and for a minute after, holding the agent's
  executable, where ADR-0041 had it run for one exchange and ADR-0040 had the clipboard helper delay an update for at
  most 10 seconds. An update ends it through its pipe.
- Rich text, HTML and other formats do not cross. An image crosses as 32-bit pixels, and one whose alpha is not
  premultiplied arrives opaque.
- An agent with a shell on the Mac can still change the setting through the CLI until permissions require approval.

## Alternatives

Point 5's archive was tried on the `tar` crate 0.4.46 on 2026-11-03 and stays the agent's own: the port made the Windows release agent 1,633,280 bytes against 1,608,192, while the Linux and macOS agents kept their bytes and the archive's 12 tests on the Mac passed on both. It would have taken `archive.rs` from 617 to 459 non-blank lines outside its tests, and added `tar` and `filetime` 0.2.29 to the Windows agent, neither compiling C. The port kept `refuse_sparse` and the refusal of type `S`.

## Amendments

- Amends points 1 and 8 of [ADR-0031](0031-long-operations-run-as-jobs.md) (the clipboard's job and the commands that start it), points 6 and 7
  of [ADR-0032](0032-agent-protocol-2.md), points 3 and 7 of [ADR-0033](0033-clones-and-runs.md) (the setting a clone and a throwaway run get), point 5 of
  [ADR-0035](0035-frames-events-and-input.md), point 1 of [ADR-0036](0036-mcp-surface.md), points 4, 9 and 12 of [ADR-0041](0041-programs-on-the-users-desktop.md) and its consequence on the
  session helper's lifetime, and the consequence of [ADR-0040](0040-guest-agent-updates-itself.md) on the clipboard helper.
- Point 5 is amended by [ADR-0043](0043-shared-folders.md): a file in a share crosses as its path.
- [ADR-0046](0046-hypervisor-disk-io.md) point 10 says what a paused machine does with the clipboard.
- Point 10 is amended by [ADR-0048](0048-the-machine-window.md): every guest's window has the Edit menu, and the window changes the
  setting through `VirtualMachineService` as `vm set` does.
- Point 8 is amended by [ADR-0058](0058-windows-accessibility-tree.md): the resident helper also reads the accessibility tree on a thread of
  its own, and stays for its refs up to 10 minutes after the last accessibility request.
- The guest-to-Mac rule is amended by [ADR-0077](0077-agent-permissions-approvals-and-leases.md): nothing the guest copies reaches the Mac while an
  agent's lease is active and not paused.
- [ADR-0079](0079-snapshots-and-machine-settings.md) adds processors, memory, the network and the snapshot policy to `MachineSettingChange`, with when each
  applies.
- [ADR-0084](0084-port-forwards-through-the-guest-agent.md) adds `forward` and `unforward`, which apply live like a share, and `changeForwards`, a
  request of several checked whole first.
- [ADR-0102](0102-guest-content-is-marked-and-bounded.md) amends it: `vm_read_clipboard` shows 32 KiB of text and the paths that fit, marked, and no
  structured content with an image.
- Point 5 is amended by [ADR-0129](0129-quarantining-files-transferred-from-guests.md): the clipboard's copies to the Mac are quarantined, take only the
  listed names and replace nothing.
- Point 5 is amended on 2026-11-02: the Mac's bsdtar packs a file with holes whole ([ADR-0032](0032-agent-protocol-2.md) point 9),
  and `osmates-agent archive extract` refuses an entry with a `GNU.sparse.*` pax record or of type `S` as a sparse file,
  before writing any of it, instead of writing its map and data under the file's name. The refusal is a
  check of each pax key, `refuse_sparse`, and an arm for type `S`.
- Amended by [ADR-0086](0086-worker-enforces-network-egress-policy.md) on 2026-11-03: `MachineSettingChange.egress` is a live setting, applied by the worker before
  osmatesd records it, and the one setting an agent may change, narrowing only.
- Point 10 is amended by [ADR-0155](0155-library-window-and-shared-engine.md) (2026-11-07): one builder, `MachineMenus.fillClipboard` in `OSMatesInterface`, makes the
  toolbar's Clipboard menu and the I/O menu's Clipboard alike: Off, Mac to Machine, Machine to Mac and Both
  Ways as checked items, on only while the machine runs or is paused; then under a Status header the
  channel's state, and under a Last Copy header what the last carry took, which way and when, and a line for
  each part it left out, in localized phrases.
- Point 5 is amended on 2026-11-08 by [ADR-0009](0009-per-vm-dock-identity.md) : a copy's progress shows in the window's toolbar only;
  the machine's Dock tile is its screen and carries no percentage.
- Points 1, 2, 3, 6, 10 and 12 are amended on 2026-11-09: Linux machines share plain text with the Mac, with `both`
  from the CLI and the app; images and files are left out with their reason; ⌘V goes back to the guest once its agent
  answers `-32007`. A Linux guest that offers an image or files is not read for them. A Linux copy that offers a
  password manager's mark, or whose types cannot be tied to it, reaches the Mac concealed.
- Amended by [ADR-0082](0082-workspaces-and-shares-on-virtualization.md) point 12 on 2026-11-09: osmatesd refuses an agent sandbox a clipboard other than off,
  whoever asks, and its window offers only Off.
- Points 1, 7, 10 and 12 are amended on 2026-11-10: a macOS guest shares text, images and files with the Mac through
  its session helper, and its set no longer runs `pbcopy`. This amends ADR-0081 point 17, the macOS half of
  [ADR-0035](0035-frames-events-and-input.md) point 5 and [ADR-0041](0041-programs-on-the-users-desktop.md) point 2.
- Amended by [ADR-0160](0160-proxy-credentials.md) on 2026-11-09: a library machine's credential grants, renewals,
  revokes and ends are setting changes osmatesd records at any time in the machine's turn; a client's change with one
  is refused, as only osmatesd makes them.

- Amended by [ADR-0165](0165-linux-creation-sets-locale-time-zone-and-keyboard.md) on 2026-11-10: a paste into a
  Linux guest presses Control with the key that gives v on the guest's first layout, `.` on `us(dvorak)`.
- Point 12 is amended on 2026-11-10 by [ADR-0043](0043-shared-folders.md)'s amendment for macOS drag and drop: the
  session helper's main thread runs AppKit's run loop as an NSApplication of the accessory policy, and the
  pasteboard's thread and the connection run beside it. An app with no window on screen may take App Nap, which
  lowers its priority and coalesces its timers, so the helper holds an activity of
  `NSActivityUserInitiatedAllowingIdleSystemSleep` from `-[NSProcessInfo beginActivityWithOptions:reason:]` for its
  life: the pasteboard's watch and AX's time limits keep their pace, and the guest still sleeps when idle. The classes
  that drag and drop needs are made with the Objective-C runtime's own C functions, since `objc2` still cannot be a
  dependency.
- Point 8 is amended by [ADR-0202](0202-app-window-spike.md) (2026-11-13): the resident helper also serves
  `windows`, hooks WinEvents on its thread at the first one, and does not idle while a windows watch is parked.

Tests: `clipboard_methods_refuse_unknown_fields`, `every_method_refuses_unknown_fields`, `a_stage_fills_ranges_in_any_order`, `a_stage_stops_at_its_limit`, `the_stage_goes_with_its_connection`, `set_refuses_a_stage_with_gaps`, `set_refuses_ranges_outside_the_stage`, `set_checks_images_and_files`, `takes_alpha_that_is_not_premultiplied_as_opaque`, `refuses_malformed_dibs`, `treats_only_name_surrogates_as_links`, `extends_paths_past_max_path`, `linux_shares_text_only`, `clipboard::linux::tests`, `macos_sets_text_only`, `a_locked_screen_names_its_user`, `errors_carry_their_data`, `a_call_crosses_the_pipe_in_frames`, `refuses_frames_that_do_not_fit`, `files_and_folders_round_trip_with_any_name`, `names_are_made_windows_names`, `refuses_entries_that_leave_the_folder_or_are_not_files`, `refuses_sparse_entries`, `refuses_a_damaged_or_short_archive`, `reads_numbers_and_pax_records_as_tar_writes_them`, `leaves_out_symbolic_links`, `reads_what_bsdtar_writes`, `bsdtar_reads_what_create_writes`, `bsdtar_and_the_archive_agree_on_names_outside_the_ansi_code_page`, `takes_names_after_minus_c`, `the_helper_reports_a_change_on_an_idle_pipe`, `a_read_goes_on_while_a_wait_is_parked`, `the_clipboard_helper_ends_with_its_pipe`, `a_copy_that_flushes_is_not_held_up`, `a_delayed_render_is_no_change`, `set_marks_the_origin`, `a_set_is_described_without_opening_the_clipboard`, `files_round_trip_with_unicode_names`, `host_content_stays_out_of_the_cloud`, `content_kept_out_of_the_history_is_concealed`, `a_set_of_files_prunes_older_staging_folders`, `the_walk_goes_past_max_path`, `a_read_stops_at_its_deadline`, `leaves_device_names_to_windows`, `the_user_packs_and_unpacks_any_name`, `ClipboardTests`, `ClipboardTests.linuxCarriesTextOnly`, `ClipboardTests.theMacTakesThePasteWhileTheGuestCanShare`, `MachineConfigurationTests`, `VirtualMachineSpecTests`, `MachineSettingChangeTests`, `GuestRequestTests`, `ClipboardSyncTests`, `ClipboardSyncTests.linuxTakesTheTextOfAPaste`, `ClipboardSyncTests.linuxEmptiesItsClipboardForFiles`, `ClipboardSyncTests.linuxCarriesTextToTheMacWhileKey`, `ClipboardSyncTests.linuxSendsTheMacNoImageOrFiles`, `ClipboardSyncTests.linuxMarksConcealedContent`, `ClipboardSyncTests.linuxFollowsEachDirection`, `ClipboardSyncTests.aLinuxAgentWithoutItsToolsLeavesThePasteToTheGuest`, `MachineSettingChangeTests.linuxSharesItsClipboard`, `VirtualMachineSupervisorTests.linuxSharesTheClipboard`, `ClipboardFilesTests`, `GuestClipboardTransferTests`, `GuestArchiveStreamTests`, `VirtualMachineRunnerTests`, `VirtualMachineSupervisorTests`, `MachineLibraryTests`, `JobQueueTests`, `GuestAgentClientClipboardTests`, `VirtualMachineToolboxTests`, `ToolSchemaTests`, `SystemPasteboardTests`, `HostFilesTests`, `HostFilesFromGuestTests.archivesAFileWithHolesWhole`, `IntegrationTests.Windows`, `checksTheClipboard`, `osmates-agent tests`, `MachineWindowMenusTests`, `clipboardChoicesFollowTheMachine`, `clipboardSaysItsStatusAndLastCopy`, `clipboardWithoutAReportOffersNothing`, `SharedWordsTests`, `builds_a_bottom_up_dibv5_with_alpha`, `reads_a_dibv5_with_alpha`, `builds_dropfiles`, `measures_utf16_text_as_utf8`, `windows_reads_the_dibv5_the_helper_sets`, `the_helper_reads_a_dibv5_from_another_program`, `composes_names`, `macos_shares_text_images_and_files`, `clipboard::macos::tests`, `appkit_and_imageio_load`, `begins_an_activity_that_keeps_app_nap_off`, `sends_messages_to_bridged_objects`, `a_private_pasteboard_gives_back_what_the_helper_put`, `an_image_crosses_as_a_png_and_back_as_its_pixels`, `an_image_past_the_limits_is_measured_not_decoded`, `a_set_is_on_the_pasteboard_before_it_is_answered`, `a_set_on_a_locked_screen_is_refused_and_writes_nothing`, `a_watch_hears_of_another_programs_copy_once_it_is_still`, `a_read_answers_a_chunk_with_its_bytes`, `a_pasteboard_that_does_not_load_answers_why_and_ax_goes_on`, `hello_waits_for_the_pasteboard_to_load`, `macos_keeps_names_as_they_are`, `ClipboardFilesTests.putsFilesInAMacOSGuestUnderTheirNames`, `ClipboardFilesTests.packsAMacOSGuestsFiles`, `VirtualMachineSupervisorClipboardTests.macOSSharesTheClipboard`.
