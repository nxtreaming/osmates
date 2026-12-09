---
status: accepted
date: 2026-12-09
---

# ADR-0246: A view captures a Wayland desktop through the ScreenCast portal, and the person's grant comes back with its restore token

- Builds on [ADR-0174](0174-remote-view-and-control.md) points 4, 5 and 7 for the capture connection, the Linux
  sources and held views.
- Amends ADR-0174 point 5's Wayland source and its 2026-12-01 amendment, whose held codes 13 and 14 and source 2 come
  back, and [ADR-0087](0087-open-source-notices-and-sbom.md)'s license policy.

## Context

- ADR-0174 point 5 planned GNOME and KDE on Wayland through the ScreenCast portal and a glibc helper on libpipewire,
  and its 2026-11-12 amendment held both until a guest check. That check, probe P1 of group run 15, never reached the
  portal. It waited for the guest agent to report the account's desktop session, which no probe machine did in 40
  minutes: the host's load reached 132 that night, the suite's GNOME row needed 584 s for its session and its KDE row
  had none in 2404 s, and no console was kept. So the run says nothing about the portal; its source does
  (xdg-desktop-portal 1.22.1, xdg-desktop-portal-gnome 50, xdg-desktop-portal-kde and KWin 6.8.4, mutter 50.7):
  - ScreenCast version 4, in xdg-desktop-portal 1.12, added `persist_mode` and `restore_token`. Mode 2 keeps the grant
    in the permission store under `$XDG_DATA_HOME/flatpak/db`, so it outlives a restart; mode 1 lasts while the
    caller's bus connection does. Asked for mode 2, GNOME's dialog shows "Remember this selection" and KDE's "Allow the
    application to do this without asking next time", both on by default, and a valid token starts the session without
    a dialog. GNOME finds the monitor again by vendor, product and serial, or by its connector in a virtual machine;
    KDE by its position. Ubuntu 26.04 has interface version 5, Fedora 44 version 6.
  - A caller outside Flatpak and Snap is a host program, whose ID comes from a systemd unit named after its desktop
    entry. The agent's helpers run in the agent's own service, so their ID is empty, and every unnamed host program
    shares one grant. Since xdg-desktop-portal 1.19.4, `org.freedesktop.host.portal.Registry.Register` names the
    program by an ID whose desktop entry exists, as the first call on its bus connection. The portal reads the caller's
    `/proc/<pid>/root`, so the caller runs as the desktop's user from a file the user can read.
  - Start waits for as long as its dialog does. GNOME closes every screencast while the screen is locked and refuses
    new ones until it unlocks.
  - Mutter's `org.gnome.Mutter.ScreenCast` and KWin's `zkde_screencast_unstable_v1` are private to their desktops and
    ask nobody. KDE's `kde-authorized` permission skips the RemoteDesktop dialog, not ScreenCast's, and is the
    administrator's to set.
- PipeWire: libpipewire's `pw_stream` is the documented client interface, and libpipewire is a glibc library. No
  pure-Rust client takes video: pipewire-native 0.2 leaves audio and video for later and loads SPA's C plugins, and
  PipeWire's native protocol documents ClientNode but calls its activation record "an internal data structure that is
  not yet ABI stable". Mutter and KWin offer each stream without a DMA-BUF modifier too, in shared memory (MemFd), as
  BGRx or BGRA, KWin also as RGBx or RGBA, with damage metadata.
- The Linux agent is a static musl build that compiles no C (ThirdParty/README.md).

## Decision

1. **The source.** While seat0's active local session is a user's Wayland session and unlocked, the root agent puts
   the PipeWire helper and the agent's desktop entry in place (point 7) and starts `osmates-agent session screencast
   <interval>` as the session's user, in its environment, with the capture connection as its standard input and
   output, as it starts X11's capture, and ends its process group when seat0 changes. A locked session still holds as
   `locked`. Any Wayland desktop whose portal shares a monitor this way takes this source, not GNOME and KDE alone.
2. **The portal.** The session helper registers as `com.osmates.agent`, whose desktop entry
   `/usr/local/share/applications/com.osmates.agent.desktop` names OSMates Agent and is hidden from menus, so the
   portal's dialog names it and keeps the grant for it; a portal without the registry takes it as an unnamed host
   program. It needs ScreenCast 4 or later with MONITOR among the source types and the hidden pointer among the
   cursor modes, else the view holds as `waylandUnsupported`. CreateSession, then SelectSources with one monitor, the
   pointer hidden, `persist_mode` 2 and the kept token if any, then Start with no parent window. Each request's
   Response is followed from before its call, on the path its handle token makes.
3. **The person's grant.** The dialog is the portal's and only the person answers it: OSMates never presses it, never
   writes the permission store and never sets `kde-authorized`.
   - Without a token the view holds as `consent` (13) at once; with one, after 5 seconds without an answer, as a token
     the portal can't use brings the dialog. The worker's credits are read meanwhile. A view that ends while the
     dialog waits closes the Start request and the session, which takes the dialog away.
   - A refusal holds the view as `consentRefused` (14) until it ends; the next view asks again.
   - The token Start gives is kept in `$XDG_STATE_HOME/osmates/screencast-token`, or `~/.local/state`'s, read and
     written by the user alone (0600 in a 0700 folder), replaced at every Start and removed when Start gave none, as
     when the person turned the remember option off. Removing the file or the portal's grant makes the next view ask.
4. **Stopping.** The portal's `Closed` signal on the session, when the person stops sharing from the desktop's
   indicator or the screen locks, stops the frames. After 3 seconds, in which the root agent ends the helper if the
   session locked, the view holds as `consentRefused` until it ends, so a stop is never undone by the token within that
   view. A view that ends closes the session.
5. **The PipeWire helper.** `osmates-agent-pipewire <node>`, a C program on `pw_stream`, runs as the user with the
   remote from OpenPipeWireRemote as descriptor 3 and its end of a socket pair as standard input and output.
   - It asks for raw video without a modifier, so shared memory, in BGRx, BGRA, RGBx or RGBA, with header and damage
     metadata of up to 16 regions; a side of 64 to 8192 and at most 16,777,216 pixels, else it says
     `unsupportedFormat` or `displayTooLarge`.
   - It keeps an image of its own in blue-first order. At each buffer it compares the 32-pixel cells its damage names,
     or every cell without damage, with the image, copies what differs and marks those cells. Of the buffers waiting
     only the newest is read, after every one's damage is taken; a buffer without an image, such as a pointer-only or
     corrupted one, keeps its damage for the next. Every buffer goes back at once.
   - Its messages are a type byte, a 4-byte big-endian length and big-endian fields: `size` (a rising generation, the
     width and height), `changed` (once until the next take) and `failed` (a held reason) by itself; `take` answered
     with `damage` (the generation and the marked cells as runs per row), `read` (a generation and rects) answered
     with each rect's pixels and `done`, or `stale` once the generation moved. The session helper holds every message
     to its bounds: lengths, rects inside the image, generations rising.
6. **The capture connection.** The session helper keeps ADR-0174 point 4's rules: `format` with source 2 (Wayland),
   'BGRA', the stream's size as size and mode, and frames at a credit as X11's, the marked cells into the 32-pixel
   grid and a full frame as bands. A failed stream holds as `captureFailed` and ends, and the worker's next
   connection starts again; a format or size OSMates can't send holds until the view ends.
7. **The helper's build and place.** `scripts/build/build-pipewire-helper.sh` builds it with llvm-mingw's clang and
   lld against Debian trixie's arm64 packages, which `ThirdParty/glibc` and `ThirdParty/pipewire` pin by
   snapshot.debian.org's SHA-1 URLs and their SHA-256s, plus the kernel's headers glibc's include. It links glibc's
   start files `Scrt1.o`, `crti.o` and `crtn.o` and nothing of GCC's, and runs with the guest's glibc, 2.34 or later,
   which the script checks, and libpipewire. The same inputs give the same bytes. The Linux agent carries it, so the
   agent's build covers it and an agent update brings a new one, and the root agent writes it to
   `/usr/local/lib/osmates/osmates-agent-pipewire`, root's and mode 0755, staged and renamed, only when it differs. A
   Linux test build other than musl carries none and holds such a view as `captureFailed`.
8. **The license policy.** glibc's start files are LGPL-2.1-or-later with GCC-exception-2.0-note (`start.S`, `crti.S`,
   `crtn.S`) and GCC-exception-2.0 (`abi-note.c`), which allow linking them without restriction; both terms join what
   may be linked.

## Consequences

- A GNOME or KDE machine on Wayland is viewed like an X11 one once the person allowed it once in the guest. That first
  time needs the machine's window on its own Mac, as the `consent` words say, since the view can't show the dialog.
- The grant follows the guest's disk: it outlives a restart, and a clone carries it while its monitor matches.
- One monitor: on a machine with several displays the view shows the one the person picked, or the one the token
  restores.
- The Linux agent grows by the helper, about 26 KB. The build needs snapshot.debian.org once per pin, cached by CI.
- What only a guest shows, and the next group run checks: the dialog's words and its remember option on Ubuntu 26.04
  and Fedora 44, the registry naming OSMates Agent, the token across a restart and on a clone, the stream's format,
  size and damage, a stop from the desktop's indicator, a lock and unlock, and the helper's place on Fedora's
  SELinux.
- Changes: ADR-0174 point 5, the Wayland source, and its 2026-12-01 amendment's points 1 and 3; ADR-0087's license
  policy in ThirdParty/README.md; ADR-0032, `capture/open` serves Wayland sessions.

## Alternatives

- Mutter's and KWin's own screen-cast interfaces: private, and nobody is asked.
- KDE's `kde-authorized`, or a write to the permission store: OSMates would grant itself what only the person may.
- `persist_mode` 1: lost with the helper's bus connection, which ends with every view.
- A pure-Rust PipeWire client in the agent: none takes video, and a client node of our own would rest on an activation
  record PipeWire doesn't keep stable.
- GStreamer's `pipewiresrc` or Python's bindings in the guest: not installed by default.
- The Screenshot portal: an image file a frame, without damage, far too slow for a view.
- The worker writing the helper's bytes into the guest, as ADR-0174 point 5 had it: a second update path beside the
  agent's own; carried in the agent, it updates with it.
- GCC's start files and libgcc: more linked code under another license for nothing a C program without C++ uses.
