---
status: accepted
date: 2026-12-02
---

# ADR-0213: The disk image shows the drag to Applications, and a copy opened elsewhere asks to be moved there first

## Context

- [ADR-0083](0083-notarized-releases-and-sparkle-updates.md) point 4 makes the release's disk image with
  `diskutil image create from`: the app and a link to Applications, with no background or layout. Finder opens it in
  the person's last view, with its toolbar and sidebar, the icons where Finder puts them and nothing that says what to
  do with them.
- Finder lays out a folder's window from the `.DS_Store` in it: the view, the frame, the background and each icon's
  place. Apple does not document its format, and no Apple tool writes one without Finder. Scripting Finder at build
  time needs a logged-in session, Automation permission and a Finder that is free. For these reasons
  [ADR-0106](0106-first-launch-setup-and-machine-creation.md) left a background out.
- dmgbuild (MIT) writes the `.DS_Store` and the background's alias itself, in Python, and makes the image with
  `diskutil image`; 2.0.0 left `hdiutil`, which macOS 27 deprecates, and makes `ULFO` by default. Given
  `background.png` with `background@2x.png` beside it, it joins them into one HiDPI TIFF with
  `tiffutil -cathidpicheck`. Other packaging tools for Mac apps use it for their disk images.
- On macOS 27.0.1 Finder draws a window's icon labels black over its background picture or colour in the dark
  appearance too: over white, mid-grey and near-black pictures and a near-black colour alike. Without a background
  they are white.
- Sparkle 2 refuses to update an app on a read-only volume (`statfs`'s `MNT_RDONLY`) or one whose path has
  `/AppTranslocation/`, and says to move it to Applications. ADR-0083 point 9 and ADR-0106 keep such a copy from
  registering `osmatesd`, but the copy runs on and says why only in the welcome window.
- Gatekeeper runs a quarantined app the person did not move with Finder from a random read-only place, as
  ADR-0083 says. Translocation ends only when the person moves the app with Finder: a copy or a move by another
  program, the app's own included, keeps it. No public API gives a translocated copy's original; `SecTranslocate` is
  SPI ([ADR-0002](0002-public-apis-only.md)).

## Decision

1. **Layout.** `scripts/release/dmg.sh make <app> <image>` makes the disk image with dmgbuild and
   `scripts/release/dmg/settings.py`: APFS, `ULFO`, the volume `OSMates`, the app at (160, 199) and a link
   `Applications` to `/Applications` at (480, 199) in icon view, 128 point icons with 14 point labels below them, no
   toolbar, sidebar, path bar, status bar or tabs, a frame the background's size, and the app's own `.icns`, which
   Xcode compiles from `Icon/OSMates.icon`, as the volume's icon. `make dmg APP=<app> OUT=<image>` runs it alone, by
   default on the tree's build into `.build/dmg/OSMates.dmg`. `make_dmg` in `release.sh` runs it on the exported app,
   then signs the image and runs `hdiutil verify` as before; notarization, stapling and `verify_dmg` are unchanged.
2. **Tool.** dmgbuild 2.0.0 and what it needs, ds_store 1.3.4 and mac_alias 2.2.4, are pinned in
   `scripts/release/dmg/requirements.txt` with the SHA-256 of every file PyPI has of each version. `dmg.sh` installs
   them as wheels only, with `--require-hashes --no-deps`, into `.build/dmgbuild` on CPython 3.11 or later, and runs
   dmgbuild with `python -I`. `release.sh` installs it in its preflight, before the archive.
3. **Background.** `scripts/release/dmg/background.svg` is the source: a light ground (`#F5F7FB`), the line "Drag
   OSMates to Applications" in the wordmark's OFL typeface at weight 620 and 22 points, as outlines, in the brand's
   text colour (`#16181C`), and an arrow in the brand blue (`#1E6CF2`) between the two places.
   `render-background.swift` renders it with AppKit into `background.png` and `background@2x.png`, in sRGB and
   committed beside it; `test-release.sh` checks that they are the SVG's size and a pair `tiffutil` takes. The frame is
   the picture's size, so the title bar covers only the picture's plain bottom strip and no window shows past the
   picture. The labels and the line are dark on the light ground in both appearances.
4. **A copy that has to move.** `AppLocation` in the domain says a copy has to move when its volume is read-only or
   its path has an `AppTranslocation` component, as Sparkle tells them. `AppSignature.location` reads it from the
   launch path, with the volume check registration makes. A launch from such a copy that runs no command shows one
   alert before any window, "Move OSMates to the Applications folder": it says why, and to quit, drag OSMates to the
   Applications folder in Finder and open it from there. Show in Finder, the default, selects the copy with
   `NSWorkspace.activateFileViewerSelecting` and quits; Quit, which Escape takes, quits. The alert runs from
   `applicationWillFinishLaunching`, which first takes the open-application and reopen Apple events itself: AppKit
   answers them with the library window, and the alert's modal loop would deliver them. The launch follows nothing,
   as a command's does: no window, notices, account, updater or menu bar extra.
5. **No move by the app.** The app neither copies nor moves itself, since only the person's move in Finder ends
   translocation.

## Consequences

- The downloaded image opens on the drag it asks for, the same size in both appearances.
- A release needs CPython 3.11 or later, which `make release` checks before it archives.
- The layout rests on Finder reading a `.DS_Store` that ds_store writes in Finder's undocumented format. A Finder that
  stopped reading it would open the image in its default view, with the app and the link still in it.
- The art changes in the SVG and is rendered again. A new line needs its outlines set again in that typeface.
- A copy on a disk image or translocated never reaches the welcome and registers nothing. The background service's
  explanation for a read-only volume stays for App Intents and `--register-daemon`.
- For a translocated copy, Show in Finder selects the copy macOS runs in Gatekeeper's temporary folder, as no public
  API names the original.
- If a later Finder draws labels white over a background in the dark appearance, they would be faint on the light
  ground; the SVG is then the one file to change.

## Alternatives

- A `.DS_Store` written by hand, or one Finder wrote kept in the repository: a binary in Finder's undocumented format
  that no review can read.
- Laying the window out by scripting Finder at build time: it needs Automation permission in a logged-in session.
- `hdiutil`: macOS 27 deprecates it.
- HFS+, dmgbuild's default: ADR-0083 makes APFS images.
- A mid-tone background that white labels would also read on: Finder draws them black on macOS 27, and black labels
  get about 4:1 there against about 12:1 on the light ground.
- The alert after the launch finishes: by then the library window and any restored window are open behind it.
- Moving the app to Applications at launch: a move by the app keeps translocation and can leave two copies.
- `SecTranslocateCreateOriginalPathForURL` to show the original: SPI.

## Amendments

- Point 4 and the consequence on a translocated copy are amended by
  [ADR-0236](0236-welcome-window-asks-the-goal.md) (2026-12-05): the alert, titled Move OSMates to Applications, says
  "OSMates is open from its disk image, so it can't run machines or update itself. Drag OSMates to the Applications
  folder, then open it from there." Show in Finder selects the original when a mounted volume holds an app with this
  copy's bundle identifier and build, found with `FileManager.mountedVolumeURLs` and `Bundle(url:)`, and the running
  copy otherwise.
