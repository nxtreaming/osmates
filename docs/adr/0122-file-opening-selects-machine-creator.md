---
status: proposed
date: 2026-10-31
---

# ADR-0122: A file opened with OSMates or dropped on its library opens the creator of its kind

## Context

- New Machine… is where a machine is made from a file: a system, then Choose…, whose panel takes that system's type.
  The app opens the file and hands `osmatesd` the descriptor
  ([ADR-0047](0047-library-window-and-machine-creator.md) point 11), and `osmatesd` checks it.
- A Mac app takes a file in four places: its window, the window's empty state, its Dock icon and Finder's Open With.
  The Dock and Open With send the same open-documents event. SwiftUI hands it to the open scene whose
  `handlesExternalEvents` strings the URL contains, ignoring case. The library takes `osmates://` links and license
  files that way. A file of another type matches no scene.
- Launch Services offers an app in Open With, and the Dock highlights it, for the types its `CFBundleDocumentTypes`
  lists. OSMates listed only its license file. DiskImageMounter exports `public.iso-image` and claims it at rank
  Default. Finder exports `com.apple.itunes.ipsw`, conforming to `public.data` and `public.executable`, and no app
  claims it. Neither is a core type, and an app declares a type another app defines as imported. `UTType.h` says
  `importedTypeWithIdentifier:` is for types the app imports and is not to be cached.
- A type does not tell a Windows ISO from a Linux one. Microsoft's Arm64 ISO starts with an ISO 9660 descriptor and an
  El Torito record, like a Linux ISO, then UDF's BEA01, NSR02 and TEA01; only its UDF tree holds `sources/install.wim`.
  The Windows media reader reads that tree before the copy, in `osmatesd`'s reader child
  ([ADR-0115](0115-windows-installation-media-and-regional-settings.md)),
  and returns a refusal as a reading rather than an error.
- The import reads another app's machine from a folder or disk the person drops on the library or the creator
  (ADR-0117).
- The welcome yields to every other sheet of the library and comes back after them; New Machine… closes it
  ([ADR-0106](0106-first-launch-setup-and-machine-creation.md) point 1).
- A creation whose copy did not finish waits for its file again, with Choose the File and Resume….
- SwiftUI's `dropDestination(for:isEnabled:action:)`, `dropConfiguration` and `onDropSessionUpdated` (macOS 26) give a
  drop's session, its operation and the item count the cursor's badge shows; `ConcentricRectangle` follows the
  window's corners.
- Linux ISO installation is not yet supported.

## Decision

1. **Where.** The library window takes a drop anywhere: the sidebar, the detail, the empty state and No Machine
   Selected, while `osmatesd` answers. The creator's first step takes one too, and its form takes one on the
   installation file row (ADR-0115). A creation waiting for its file takes one on its detail. One file per drop, with
   the copy cursor and a badge of 1. A border concentric with the window's corners shows while a drag is over the
   library. The empty state reads "Create a machine with Linux, macOS or Windows, or drop an ISO or IPSW file here."
2. **Open With and the Dock.** `OSMates/Info.plist` imports `public.iso-image` and `com.apple.itunes.ipsw` as their
   exporters declare them, and lists both as one document type, role Viewer, rank Alternate. Finder's Open With and
   the Dock offer OSMates; a double-click on an ISO still mounts it. The library's scene and view take `file:` URLs
   beside the app's links, so every file opened with OSMates reaches `LibraryView.open(_:)`, at a cold launch and with
   the library closed too. The app delegate gets no `application(_:open:)`: SwiftUI's delegate already hands the event
   to the scene.
3. **One entry.** A dropped URL goes through the same `open(_:)` as an opened one. A license file is installed. Any
   other file becomes an `OpenedFile`: its name and its kind, told by its content type once a Finder alias or a symlink
   is followed (`HandedFiles.resolved`), as the open panel does. The app opens it as a `HandedFile` only when it
   conforms to `UTType(importedAs:)` of an ISO image or an IPSW file, and reads none of its bytes; a folder, a package,
   a pipe or any other file is opened by nobody. The import adds its machine folders and disks to the same router, and its
   import form takes them.
4. **Waiting.** `WindowRequests` keeps the newest file until the creator takes it; a newer one replaces it and closes
   the older descriptor. The library opens the creator once `osmatesd`'s status is loaded and no other sheet is up,
   and again when a creator that did not take the file closes. The welcome yields to it as to the other sheets: it is
   not marked shown, and it comes back after the creator. A welcome on screen goes before the creator opens, one sheet
   at a time; one that has not appeared yet only yields. New Machine… still closes it. While `osmatesd` does not
   answer, the library names the waiting file.
5. **An open creator.** Its first step takes the file at once. A form takes a file of its kind and keeps what was typed,
   as Choose… does. On a form of another kind, or while Create runs, the file waits, and the sheet says above its
   buttons that it opens once the person goes back or closes the form. A form whose Create failed takes it; one that
   created takes none, and the file opens a new creator once the sheet has gone. The form's file row refuses a file of
   another kind under the row and keeps its own file. The disk image row of Linux from a Disk Image takes any file, as
   its panel does ([ADR-0090](0090-linux-machines-from-arm-disk-images.md)).
6. **What starts.** On the first step:
   - An IPSW opens macOS from an IPSW File with it. Its version is checked after the copy, as before.
   - An ISO: the first step shows "Checking <file>…" with the systems and Continue off, and `osmatesd` reads it through
     `inspectInstallationFile` for Windows, the same read used for Choose…. Media with Windows opens the Windows form
     with the file and that reading, without a second read. A Windows ISO it cannot install, such as one for x64 PCs,
     an older build, a split image, an unreadable volume or one with no client edition, shows its reason under the
     file row with Microsoft's link (ADR-0115). `notUDF` and `noWindowsImage`, for which
     `WindowsMediaProblem.holdsWindows` is false, mean no Windows: the first step stays, with the refusal.
   - Any other file: the first step, with the refusal at once, without asking `osmatesd`.
   - A file the app could not open is the creator's alert. A later file wins over an earlier one's read, and choosing
     a system ends any read.
7. **A creation waiting for its file.** A file of the type its panel takes (`LibraryEntry.neededFileKind`) resumes
   it, as Choose the File and Resume… does, and `osmatesd` checks it as before. Another type is refused under the
   interruption; `LibraryModel.resume(_:dropped:)` decides and keeps the refusal until the creation resumes or another
   is selected. No creator opens.
8. **The refusals.** `OpenedFileProblem` in Domain words them as `Explanation`s
   ([ADR-0104](0104-shared-errors-and-recovery-actions.md)): `wrongInput`, no action, no
   `ServiceError` case, since the app is their only surface.
   - "<file> is neither an ISO image nor an IPSW file. Drop Microsoft's ISO image of Windows 11 for Arm or an IPSW
     file of macOS, or choose a system below."
   - "<file> is not an ISO image of Windows: OSMates finds no Windows Setup in it. OSMates installs only Windows 11
     for Arm from an ISO image. For Linux, choose a cloud image below, or Linux from a Disk Image with your
     distribution's arm64 cloud image."
   - "<file> is not an ISO image." (or an IPSW file, or a disk image), with what that system installs from.
   On the first step the refusal shows above the systems in red, as the form's errors do, and VoiceOver announces it.
   Choosing a system clears it. No creation is recorded and nothing is copied.
9. **Nothing past Choose….** The file meets the creator's form, rules, room check, descriptor and Create. Nothing is made
   before the person presses Create, whoever opened the file.
10. **Keyboard and VoiceOver.** New Machine… (⌘N), the system, Continue, Choose… and Choose the File and Resume… do
    the same from the keyboard, and Finder's File > Open With from its menus. The library's drop destination has an
    accessibility drop point, "Create a machine from this file", which VoiceOver's drag and drop uses. The border is
    hidden from accessibility.
11. **Linux ISOs.** Until Linux ISO installation is supported, a Linux ISO is refused as holding no Windows. That support adds its reading and its choice,
    and `open(_:)` routes to it.

## Consequences

- Dropping, Open With and the Dock reach one function and one creator. Tests reach all of them with
  `XCUIApplication` opening a file, Launch Services opens and Finder drags.
- The import can take the same drop and `open(_:)` for a machine's folder or disk; its ADR amends this one.
- Any process can open a file with OSMates. It only opens the creator with that file; the person dismisses it or
  presses Create.
- A waiting file keeps its descriptor open, so its volume does not eject until the creator takes it, a newer file
  replaces it or the app quits.
- Where nothing else claims IPSW files, double-clicking one opens OSMates. IPSW files for iPhone and iPad share the
  type; they reach the macOS form and are refused after the copy, as through Choose…. A quarantined IPSW conforms to
  `public.executable`, so macOS may ask once before it hands one over; `OpenedFileUITests.testAQuarantinedIPSWOpens`
  records whether it does.
- The CLI and MCP do not change: `vm create --iso` and `--ipsw` stay their way to hand a file. No new parser reads
  the file in the app, so no fuzz target is added
  ([ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md)).

## Alternatives

- Telling an ISO by its name or its ISO 9660 volume label in the app: the app would read untrusted bytes, and the Windows media
  reader already knows.
- Opening the Windows form at once and leaving it on a reading without Windows: the form would show a system the file
  is not.
- An alert on the library for a refusal: the next step, choosing a system, is on the creator's first step.
- Replacing a filled form of another kind with the file: what the person typed would go without a word.
- `application(_:open:)` in the app delegate: a second router beside SwiftUI's.
- Rank Default or Owner: an ISO's double-click would stop mounting it.
- A drop that takes only ISO and IPSW types: other files would bounce back without a word, and the import needs folders
  and disks there.

## Amendments

- [ADR-0006](0006-project-structure-and-tooling.md): `OSMates/Info.plist` also imports ISO images and IPSW
  files and lists them as documents the app views, at rank Alternate.

- [ADR-0047](0047-library-window-and-machine-creator.md) point 3: the library's scene takes every file opened
  with OSMates; point 10: a file opened or dropped opens the creator at the form of its system, and the first
  step takes a drop; point 11: such a file is handed as a chosen one, and its descriptor stays open while it
  waits for the creator; point 12: the grey area covers a file the person drops or opens with OSMates.

- [ADR-0095](0095-paid-builds-and-license-files.md) point 8: a
  license file dropped on the library is installed as one opened from Finder.

- [ADR-0106](0106-first-launch-setup-and-machine-creation.md) point 1: the
  welcome yields to a creator opened for a file as to the other sheets, without `WelcomeShown`, and comes back
  after it.

- [ADR-0115](0115-windows-installation-media-and-regional-settings.md)
  point 10: the file row takes a file of its form's kind and refuses another under the row; the reading
  decides whether an ISO opens the Windows form.

- [ADR-0122](0122-file-opening-selects-machine-creator.md): the
  [threat model](../threat-model.md): any app may hand the app a file, which only opens the creator.

- [ADR-0122](0122-file-opening-selects-machine-creator.md):
  Point 2's document types stay ISO images and IPSW files, so such a machine comes by a drop.

- Points 3 and 6 are amended by [ADR-0117](0117-imported-windows-machines-keep-system-uuid.md):
  a folder, a package or a disk file an import reads is another app's machine, which opens the import's form,
  and a creation waiting for one takes it dropped on its detail; the form's file row still takes only
  installation files.

- Point 3 and its amendment of
  [ADR-0095](0095-paid-builds-and-license-files.md)'s point 8
  are amended by
  [ADR-0141](0141-license-files-and-payment-messages-removed.md):
  no license file is installed, a `.osmateslicense` file is a file like any other, and `LicenseUITests` is
  gone from the tests still to run.

- Point 11 is amended by [ADR-0204](0204-more-linux-isos-and-installs-by-hand.md) (2026-11-13): an ISO without
  Windows is read again as Linux from an ISO, and one with an arm64 loader opens that form with the file; any other
  stays on the first step with the reason a Linux machine would not start from it. The refusal of an ISO without
  Windows names Linux from an ISO File.

Tests: `OpenedFileUITests`, `LicenseUITests`, `OpenedFileProblemTests`, `WindowsMediaTests.holdsWindows`, `MachineCreatorOpenedFileTests`, `MachineCreatorModelTests.aDroppedFileIsReadAsAChosenOne`, `MachineSettingsModelTests`, `MachineSettingsModelTests.theNewestCreationFileWaitsAndIsTakenOnce`, `LibraryModelTests`, `LibraryModelTests.neededFileKind`, `LibraryModelTests.aDroppedFileResumesACreationOnlyWhenItIsOfItsKind`, `HandedFilesTests`, `ServiceWordsScanTests`, `CreatorUITests`, `InstallUITests.testDropsAnISOOnTheFileRow`, `AppLinkUITests`, `OnboardingUITests`.
