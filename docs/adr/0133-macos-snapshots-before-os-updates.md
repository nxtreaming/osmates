---
status: proposed
date: 2026-11-10
---

# ADR-0133: A macOS machine is saved while Software Update offers it an update, and before OSMates installs one

## Context

- Some updates installed inside a macOS guest leave it at a black screen or with about 1.75 GB of usable memory
  ([known issues](../guide/known-issues.md)). The update carries new firmware for the virtual machine, which macOS
  writes into the machine's auxiliary storage, so a way back has to bring back that storage with the disk.
- A snapshot clones the disks, the auxiliary storage and, when asked, the memory
  ([ADR-0013](0013-live-snapshots.md) point 1). A revert puts all of them back
  ([ADR-0079](0079-snapshots-and-machine-settings.md) point 2).
- Apple documents no interface by which a program inside macOS learns that an update is downloaded, prepared or
  about to install, or by which it can hold the restart that installs it. Device management's update status needs an
  MDM enrollment, which a guest does not have. The unified log and the files Software Update keeps are not
  documented.
- Virtualization.framework reports a stop and an error, never a restart inside the guest
  ([ADR-0108](0108-input-coordinates-reference-display-frames.md)). The host sees the agent's connection end and
  come back.
- `softwareupdate(8)` on macOS 27: `--list` needs no admin rights and lists each offered update as a `Label` line and
  a `Title` line whose fields include `Version` and, for an update that restarts the Mac, `Action: restart`.
  `--install <label> --restart --user <owner> --stdinpass` installs one with an owner's password read from standard
  input on Apple silicon. "If the user invoking this tool is logged in then macOS will attempt to quit all
  applications, logout, and restart. If the user is not logged in, macOS will trigger a forced reboot if necessary."
- On this Mac (macOS 27.0.1, 26A434) on 2026-11-10, `softwareupdate --list` printed:

  ```text
  * Label: Command Line Tools for Xcode 27.2-27.2
      Title: Command Line Tools for Xcode 27.2, Version: 27.2, Size: 521120KiB, Recommended: YES,
  * Label: macOS 27.2.1-26B131
      Title: macOS 27.2.1, Version: 27.2.1, Size: 6065189KiB, Recommended: YES, Action: restart,
  ```

  The tools carry a version with macOS's major and do not restart; only the restart tells the two apart.
- Apple's deployment guide: authorizing a macOS update on Apple silicon needs a volume owner, and the account that
  first set up the Mac is one. Apple's Mac User Guide: when updates are available, the person can install them right
  away or later that night.
- The macOS agent runs as root, reports `kern.osproductversion` in `guest/info` as "macOS 27.0.1", and runs a program
  as a named account. osmatesd keeps the account's password in the Keychain
  ([ADR-0034](0034-signing-in.md), [ADR-0080](0080-macos-creation-installs-guest-agent.md)).
- `VZMacOSInstaller` installs a restore image "on the specified virtual machine", which must be stopped. Apple
  documents it only for a new machine ("Download a macOS restore image and install it in a new VM") and says nothing
  of what it does to a disk that already holds macOS and someone's files. Recovery's Reinstall macOS downloads from
  Apple, not from a restore image.
- Owner decisions: an action whose undo point cannot be taken is not made; the watch saves every 6 hours on an
  offer's first day, then daily, with no switch.

## Decision

1. **Two triggers, both OSMates'.** No documented signal says an update is about to install, so OSMates saves the
   machine at points it controls:
   - **The watch.** While Software Update offers a running machine an update that restarts it, osmatesd saves the
     machine every 6 hours on the offer's first day, then every day.
   - **Update macOS….** OSMates lists the offered updates, saves the machine, and only then has macOS install the
     chosen one. If the save fails, nothing installs.

   Only library macOS machines take part, not temporary machines, templates or machines from spec files. Linux and
   Windows machines are untouched.
2. **The listing.** `/usr/sbin/softwareupdate --list` as root through the agent, never a shell, within 180 seconds
   and 64 KiB. `SoftwareUpdateListing` reads at most 32 items: a label (printable UTF-8, at most 128 bytes, not
   starting with `-`, nothing hidden), a title made printable and cut to 256 bytes, a version only when it is 1 to 4
   numbers of at most 3 digits, the size in KiB, recommended, and whether it restarts (`Action: restart` or
   `shut down`). Anything else is left out. Of the items that restart, the update is the highest version above the
   guest's with the guest's own major, else the first without a version; the highest of a higher major is an
   upgrade, which the watch saves for and OSMates never installs. A listing that times out or exits non-zero failed;
   one that exits 0 with no item offers nothing.
3. **The watch.** `MacOSUpdates`, a use case beside `AutomaticSnapshots`, hears the supervisor's events and checks
   running machines every minute:
   - At each connection of the agent it reads `guest/info`'s version once. A machine already running when osmatesd
     starts counts its agent's answer as a connection.
   - It lists 2 minutes into a connection unless a listing ran within 30 minutes, then every 6 hours.
   - When an update or upgrade that restarts is offered, it saves the machine if its newest save from the running
     version is 6 hours old while the offer is under a day old, else a day old, or there is none. A save takes the
     policy's memory and, when memory is refused, the disks, as scheduled snapshots do.
   - A failed listing waits 30 minutes and is logged. A failed save waits 30 minutes and is a
     `macOSUpdateNotSaved(offered:reason:)` event. Notices tells the person once for each machine and offered version,
     with Show Snapshots ([ADR-0110](0110-daemon-decides-app-delivers-notifications.md)): an update installed from
     the guest's own System Settings meanwhile has no way back, and the event alone would say so only after it.
   - It leaves alone a machine that is not running, a machine in a worker of another build, every machine while an
     update of OSMates drains, and a machine Update macOS… works on.
   - A Debug osmatesd takes the text of the file `TestSoftwareUpdateListing` names in its defaults as every guest's
     listing, for guest checks on a guest Software Update offers nothing. A Release build has no such default.
4. **The snapshot.** Origin `beforeMacOSUpdate` with `from` (the guest's version), `to` (the update), `upgrade` (a
   higher major offered) and `requested` (Update macOS… or the watch). Named "Before macOS 27.2", "Before macOS 28.0"
   when only an upgrade is offered, or "Before a macOS update". It is taken whatever the policy's switches say, with
   the policy's memory, and the policy's Keep counts it as a kind of its own, as `beforeUpdate` is
   ([ADR-0094](0094-snapshots-before-machine-version-changes.md)), except the way back of point 5, which Keep never
   deletes. Like every automatic snapshot it goes into the
   audit trail with its origin ([ADR-0098](0098-persistent-audit-trail-with-hash-chains.md)). `snapshot list` and `vm_snapshots` say "while
   Software Update offered macOS 27.2 to 27.0.1" or "before OSMates installed macOS 27.2 over 27.0.1"; the
   Snapshots view's Origin column says macOS Update.
5. **The record.** `config.json` has `macOS`: the version the agent last reported, when, the offer and when it was
   first seen, the last listing, and the way back. The watch writes it in the machine's settings turn. A version
   other than the recorded one is a `macOSChanged(from:to:wayBack:)` event, audited, which names the newest save from
   the old version by identifier and name, or says none was saved. The watch and Update macOS… both record it.
   - That save is the way back, which the record keeps until the next change, or the one before it when nothing was
     saved from the version between. Retention counts it as kept: after an update, Software Update in the new
     version offers the next one, and with Keep 5 the watch's saves from the new version would delete the way back
     within about two days, while a machine left with 1.75 GB of memory is the case that needs it. A person may still
     delete it.
   - A revert drops the record, the way back's mark with it, since the guest is the snapshot's again; a clone of a
     machine keeps it, a clone of a snapshot has none.
   - `vm info` and `vm_info` add one line: the version, what Software Update offers and when it was checked, the
     newest save, and the way back while it exists. Only checked versions and OSMates' own snapshot names reach
     agents.
6. **Update macOS….** A job, `updateMacOS(machine:label:install:)`, the person's only: an agent's session is refused
   it (`personOnly`); an agent runs softwareupdate itself after `vm_snapshot`.
   - Refused before anything is saved: no such library machine, not macOS, temporary, not running or paused, no
     agent answering, a version it cannot read, another Update macOS… on the machine, no account, no password kept
     (`noPassword`, whose action keeps it).
   - It lists and records the listing. With `install` false it ends there. A label it names must be offered,
     restart the machine and not be an upgrade. With no update it ends saying the machine is up to date, naming an upgrade if one is offered.
   - It saves the machine as "Before macOS <to>" with `requested` true. If the save fails, the job fails with
     `notSaved` and the reason, and installs nothing.
   - It runs `softwareupdate --install <label> --restart --user <account> --stdinpass` as the machine's account, the
     one whose password the Keychain keeps and which the machine's set-up made, so a volume owner, whoever is signed
     in at the screen. The request has no timeout, so the agent never kills it: a download of several GB and its
     preparation can pass the hour a guest process may have. The follow rule bounds it, 90 minutes of the agent's
     silence, and so does the person's Cancel, which stops following and leaves the install to the guest. The password and a
     newline go on standard input and nowhere else: not in the request, the job's output, events, the trail or a
     log. softwareupdate's lines go into the job's output, each within 512 bytes; a line holding the password is
     replaced by "(a line with the password, left out)".
   - Outcomes: a non-zero exit fails the job with the last 10 lines, the account and "Snapshot "<name>" (<id>)
     stays."; an exit 0 with no restart within 10 minutes ends with "softwareupdate finished and macOS did not
     restart"; the agent's connection ending, or the program lost to a restart, is the restart, and the job waits up
     to 90 minutes for the agent, then says the version went from 27.0.1 to 27.2, or is still 27.0.1, or has not come
     back, each with the revert to the snapshot by name and identifier; a machine that stopped instead says so.
     Cancel stops following; once softwareupdate runs, the install goes on in the guest.
   - From the save to the end, the agent's silence is the install's restart: the machine's watchdog
     ([ADR-0158](0158-watchdog-restarts-unresponsive-machines.md)) neither restarts nor stops it, its refusal naming
     the update, and Notices counts the machine as installing, so the restart is no hang to notify
     ([ADR-0110](0110-daemon-decides-app-delivers-notifications.md)).
7. **Surfaces.** The library's Machine menu and context menu have Update macOS…, off unless the machine is a running
   library macOS machine with its worker. Its sheet (`UpdateMacOSSheet`, `UpdateMacOSModel`) lists what Software
   Update offers, installs the update of the machine's own major with Update, and asks for the account's password
   with a secure field when the job answers `noPassword`, keeping it in the Keychain as `vm password` does. A guest
   agent that does not answer is the listing's own refusal in the sheet. The sheet follows the job and may close
   while it runs; the job goes on. `osmates vm update-macos <vm> [--list] [--update <label>] [--json]`. `snapshot revert` to a
   `beforeMacOSUpdate` snapshot adds "Software Update may install macOS 27.2 again. To stay on 27.0.1, turn off
   automatic updates in the machine's System Settings." MCP gets no tool: the tool list has a budget
   ([ADR-0120](0120-mcp-tool-list-size-budget.md)), and `vm_snapshot` then `vm_exec` does it. `job_status` gives the
   job's result, which only the person's own client sees.
8. **A newer macOS without the update inside the guest.** OSMates never runs `VZMacOSInstaller` over an existing
   machine: Apple documents it for a new machine only. The way to a newer macOS without the in-guest update is a new
   machine from that version's restore image, with files moved through a shared folder or `vm copy`.
9. **Layers.** Domain: `MacOSVersion`, `SoftwareUpdateListing`, `MacOSUpdateChoice`, `MacOSUpdateSchedule`,
   `MacOSUpdateMark`, `MacOSRecord`, `SoftwareUpdateCommand`, `MacOSUpdateResult`, `MacOSUpdateProblem`, the origin
   and the events. Application: `MacOSUpdates` (watch and job), `AutomaticSave` shared with `AutomaticSnapshots`, the
   record and the way back's retention in `MachineLibrary`, the job in `JobQueue`, the notice in `Notices`. osmatesd
   composes it and hands it the supervisor's events. Presentation: the action and `UpdateMacOSModel`. Adapters: the
   CLI command, the toolbox's line, the snapshot words, the sheet and the notification's action.

## Consequences

- A running macOS machine runs `softwareupdate --list` at each start and every 6 hours: about 15 seconds of the
  guest's time and a request to Apple. That can make the guest find an update before its own daily check.
- While an update is offered the machine gets a save every 6 hours of its first day, then one a day, 5 kept by
  default. A machine kept on an older macOS on purpose keeps getting one a day.
- Once the update installs, each older save pins the old system's blocks, several GB each, which `snapshot list`
  shows.
- An update installed within minutes of its offer, before a listing, has no save; the `macOSChanged` event says so.
  Update macOS… always saves first.
- The way back stays beside Keep's count, several GB, until macOS changes again or the person deletes it.
- The install restarts the machine as the account: apps of a signed-in account are asked to quit; another account
  at the screen gets a forced restart.
- The account's password goes into the guest for `--stdinpass`, as it does for `vm sign-in` and the creation's
  set-up, and only on the person's Update macOS….
- A lying guest can list fake updates: at most one save every 6 hours per machine, which Keep bounds, named with
  checked versions only. It can report a fake version, which only names another snapshot in an event.
- Reverting to a save taken while the update was offered can let macOS install it again; turning off automatic
  updates in the guest's System Settings keeps it.

## Alternatives

- Watching the guest's unified log, `/Library/Updates`, the update volume or Software Update's preferences for a
  staged update: none is documented.
- `softwareupdate --list --no-scan` for a cheaper watch: on macOS 27.0.1 it printed nothing in 170 seconds.
- A save when the agent gets SIGTERM at a restart: the restart that installs comes after macOS staged the update, so
  the save would hold it, and the agent cannot hold the restart.
- A save at every guest restart: Virtualization.framework reports none.
- A switch in the snapshot policy: a person who turns it off has no way back from Apple's bug, and Keep bounds the
  cost.
- Turning off the guest's automatic updates: the person's setting, and only device management documents it.
- Installing an upgrade to a new major: it needs the person to agree to Apple's license, which System Settings in the
  guest shows.
- Running softwareupdate as root: macOS then forces the restart and apps quit without saving.
- Installing a restore image over an existing machine, or Recovery's Reinstall macOS: point 8.
- An MCP tool: two calls do it, and the tool list has a budget.

Tests: `MacOSUpdateTests`, `MacOSUpdateTests.pruneLeavesTheWayBack`, `MacOSUpdateTests.theInstallRunsWithoutATimeout`, `MacOSUpdatesTests`, `MacOSUpdatesTests.pruneLeavesTheWayBack`, `NoticesTests.aMacOSUpdateWithoutASaveIsToldOncePerVersion`, `UpdateMacOSModelTests`, `ActionPlacementTests.theContextMenu`, `MachineActionsParityTests.refusalsSayWhy`, `AgentOperationTests.specFilesPasswordsSettingsAndSharesAreNeverAllowed`, `DomainFuzzTests` (`softwareupdate-listing`), `ThreatModelTests`, `SnapshotWordsTests.eachOriginHasAColumnWordAndASentence`, `VirtualMachineToolboxSnapshotTests`.
