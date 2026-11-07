# ADR-0094: A machine's first start on another version of OSMates saves it first, and earlier releases stay downloadable

- Status: accepted. Roadmap RL-16. Amends:
  - points 1 and 3 of [ADR-0079](0079-snapshots-and-machine-settings.md): a snapshot's origin may be an update, and
    that snapshot is taken whatever the policy's switches say and kept by its `keep`;
  - point 10 of [ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md): a machine an update
    marked is saved before it comes back, and one whose save fails stays as it was, its mark included;
  - points 2 and 4 of [ADR-0014](0014-machine-bundles.md): `config.json` has `lastBuild`, and from the first release
    on its version moves only for a change the release before cannot read and rewrite;
  - points 1, 5 and 7 of [ADR-0033](0033-clones-and-runs.md): a clone of a machine keeps its `lastBuild`, a clone of a
    snapshot has the build that made the clone and an ephemeral clone has none; an ephemeral machine and a throwaway
    run are never saved this way;
  - point 5 of [ADR-0092](0092-user-docs-live-in-this-repository-and-osmates-com-publishes-each-releases.md): the
    notes end with "Earlier version";
  - point 7 of [ADR-0083](0083-notarized-releases-and-sparkle-updates.md): no script deletes a published disk image.
  Point 3 is amended by
  [ADR-0114](0114-windows-drivers-change-after-a-snapshot-and-the-firmware-framebuffer-is-the-way-back.md): a start that
  saves the machine for a new version takes no second snapshot for the app's Windows drivers, whose pass names that
  snapshot.
  Point 8 is amended in place by
  [ADR-0154](0154-a-beta-mac-links-to-osmates-com-for-its-gated-updates-and-each-release-is-announced-in-discord.md)
  (2026-11-05): the earlier version's link is under `OSMATES_DOWNLOADS`, which a tester opens signed in at osmates.com
  while the beta is private.
  Point 7 is amended by
  [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
  (2026-11-07, roadmap UI-17 part 6): the Snapshots window is the library's Snapshots view, whose Origin column says
  Update and whose inspector says "Saved before OSMates 0.3.0 first started it". Evidence:
  `SnapshotWordsTests.eachOriginHasAColumnWordAndASentence`.
- Date: 2026-10-28
- Evidence: `SnapshotOriginTests`, `SnapshotPolicyTests`, `MachineConfigurationTests` (`buildBefore`),
  `AppBuildTests` (`isIdentical`), `MachineLibraryTests` (the build a creation, a clone, a start and a revert record),
  `VirtualMachineSupervisorUpdateSnapshotTests`, `VirtualMachineSupervisorBringBackTests`, `AgentGateTests`,
  `VirtualMachineToolboxSnapshotTests`, `ReleaseNotesTests`, `scripts/test-appcast.sh`.
  `VirtualMachineSupervisorUpdateSnapshotTests.savesAStoppedMachineBeforeItsFirstStartOnAnotherVersion` fails with the
  start's snapshot taken out, and `aRevertThatEndsDuringTheSnapshotLeavesTheStartToBootItsDisk` without the start's
  second read. To come, in the group run after the merge, one guest at a time: `IntegrationTests.Update`
  with the app `make update-variant` builds, on a library Debian 13 machine suspended across the update, one stopped
  before it and taken back to the earlier build, a clone of `winbase-dd8add0` on the engine and a clone of a macOS
  machine, and `IntegrationTests.Snapshots`.

## Context

- An update drains the old `osmatesd`, and the new one brings the machines back
  ([ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md)). Nothing kept a machine as it
  was before the new build first ran it. A release whose engine, guest agent or device configuration breaks a guest
  left the person only their own snapshots.
- What a release changes in a machine:
  - On the engine: the engine, whose revision is the SHA-256 of its sources (ADR-0093 point 12), and the Windows
    agent. The firmware is the bundle's `firmware.fd`, copied from Debian's EDK2 package when the machine was made; no
    update touches it.
  - On Virtualization.framework: the configuration the worker builds, a Linux machine's seed and the guest agent. The
    EFI ROM and macOS' boot are the framework's and come with macOS: `VZEFIBootLoader` takes only a variable store.
  - The guest agent: a worker replaces any other build at the first connection
    ([ADR-0040](0040-guest-agent-updates-itself.md)), an older one included. The Windows agent's version resource
    carries the release's version
    ([ADR-0089](0089-the-windows-agent-carries-a-version-resource-and-ships-unsigned.md)) and the macOS agent's
    signature its time ([ADR-0083](0083-notarized-releases-and-sparkle-updates.md)).
- Every release has its own version: `appcast.sh fetch` refuses one that is not newer than the feed's newest or whose
  disk image is served. Development builds are signed too and keep the tree's version, so a rebuild has another
  `kSecCodeInfoUnique` and the same version. Every build without a signature is the one build `unsigned`.
- Every start of a library machine goes through the supervisor's `startMachine`: `vm start`, the app's Start, an
  agent's `vm_start`, jobs, a workspace's diff, `osmates run`'s clone and ADR-0093's bring back. An agent's start takes
  its session's snapshot first ([ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 10). A revert that
  boots and a creation launch their workers themselves.
- A snapshot of a stopped or suspended machine clones its files: the disks, the variables, the TPM state, the
  auxiliary storage and, when asked, the suspension's memory, which a resume then moves to the trash
  ([ADR-0064](0064-hypervisor-memory-and-suspend.md) point 16). It needs the room a start needs
  ([ADR-0073](0073-machines-keep-room-consoles-and-kernel-faults.md)). An image that still shares its blocks pays
  APFS's separation at its next start, before the guest runs
  ([ADR-0053](0053-disk-image-copies-take-the-clone-work.md)).
- `config.json` has a version; an OSMates that finds a newer one leaves the bundle out of its library and never
  rewrites it ([ADR-0014](0014-machine-bundles.md) point 4). Within one version, decoding ignores keys it does not
  know, and encoding drops them. A snapshot's manifest has no version; one that does not decode is left out of the
  listing.
- Sparkle's `generate_appcast` keeps the 3 newest items of each branch and moves the archives that leave the feed to
  `old_updates/` in its own folder. The feed has a default channel and `beta`; a beta build carries its channel.
  `make publish` uploads only the files the bucket lacks, and deletes nothing.
- The owner decided for UI-04 that an action whose undo point cannot be taken is not made.

## Decision

1. **The record.** `config.json` has `lastBuild`, the `AppBuild` (version, signature, engine revision) that made the
   machine, last started it or last reverted it. `MachineLibrary` writes it when it makes a machine's configuration,
   at a start once the start's snapshot is taken or found not needed, and at a revert, whose state is the target
   snapshot's, which stays. It writes it when any of the three fields differs, since `AppBuild`'s equality is the
   signature alone and every unsigned build shares one. A clone of a machine keeps its source's: it holds the state the
   source last ran. A clone of a snapshot has the build that clones it, as a revert does. An ephemeral machine records
   nothing, and an ephemeral clone starts without a record. A machine without one takes no snapshot; bundles made
   before this change start that way, and nothing is migrated. A record that cannot be written leaves the next start
   to save the machine again.
2. **Another version.** A start is a machine's first on another version when its `lastBuild`'s version is not the
   version of the `osmatesd` that starts it. That is every update and every downgrade between releases, on both
   engines, whatever the release changed: the engine, the agents, the device configuration or the Linux seed. A
   rebuild of one version, as on a development Mac, is not. Nothing the guest reports takes part. Firmware is not
   compared: an engine machine's is its bundle's, and a Virtualization machine's comes with macOS. A later change that
   replaces a bundle's `firmware.fd` adds it to what a snapshot holds first, since the TPM measured it.
3. **The snapshot.** `startMachine`, in the machine's turn, after its checks (busy, a worker of another build, the
   update's gate, ADR-0073's room) and the start's own refusals (memory the person saved that cannot be read,
   `--without-network` on a machine suspended with its network), and before it resumes, discards or writes a seed,
   takes it through `takeSnapshot(of:origin:includingMemory:)`, the one path of every snapshot (ADR-0079 point 10):
   - origin `beforeUpdate(from:to:)` with both builds, named "Before OSMates <version>";
   - a stopped machine's disks and files; a suspended machine's disks as its suspend left them, and its memory too
     when its policy saves memory and the start resumes it. That memory is cloned, not saved, so
     `SavedMemoryRefusal` has nothing to ask;
   - taken whatever the policy's switches say, as an agent session's is, and kept by the policy's `keep` for its
     origin, as the snapshots before reverts and by schedule are: retention deletes the oldest beyond it, never a kept
     one or the newest;
   - once the machine runs, its status begins `Saved as snapshot "Before OSMates <version>" first.`, also when memory
     the update saved does not load and the machine starts from its disk instead.
4. **A snapshot that fails.** The start is refused with the reason (`snapshotFailed`) and an `automaticSnapshotFailed`
   event. No worker is launched and `lastBuild` stays, so the next start tries again. A machine an update marked
   keeps its mark, and the bring back reports it not started with the reason, which the app's notification shows
   (ADR-0093 point 17).
5. **Every start.** `vm start`, the Start of the library and of the machine's window, `vm_start`, jobs, a workspace's
   diff and the bring back, machines suspended across the update among them, go through `startMachine`. An agent's
   `vm_start` takes its session's snapshot first and this one second; each is kept by its own rule, and Undo Agent
   Session goes to the session's. An ephemeral machine, `osmates run`'s clone included, is never saved this way. A
   machine from a spec file is not in the library and has no snapshots. A revert that boots takes none: it boots the
   target snapshot's state, and the state it leaves is in the snapshot the revert takes first when its policy says so
   (ADR-0079 point 2).
6. **Suspended machines and saved memory.** At a start of a suspended machine the order is this snapshot, the record,
   then ADR-0064's resume, or ADR-0093 point 10's discard of memory the update saved that the new build does not
   load. Memory the person saved that does not load leaves the machine suspended (ADR-0064 point 16) with this
   snapshot taken; a stop that discards the memory and a start then boot the disk with no second one. A revert to a
   "Before" snapshot whose memory another engine revision saved boots its disk (ADR-0093 point 12). A revert takes no
   turn of the machine, so the start reads the machine and its suspension again once this snapshot is taken: one
   that ended meanwhile leaves the start to boot what it put back, and one still going refuses the start.
7. **Surfaces.** `snapshot list` and `vm_snapshots` say "before its first start on OSMates 0.3.0, after 0.2.0", the
   Snapshots window "Saved before OSMates 0.3.0 first started it", and the Snapshots pane's footnote and
   `snapshot auto`'s help that a machine's first start on a new version begins with one. `vm info --json` has
   `lastBuild`. No switch, option or tool is added.
8. **Earlier releases stay downloadable.**
   - The bucket keeps every `OSMates-<version>.dmg` at its URL: `make publish` uploads only what it lacks, never
     rewrites a name and deletes nothing, and no script does.
   - The appcast keeps Sparkle's 3 newest items of each branch. A release downloads every disk image the published
     feed names and checks its EdDSA signature before it adds its own item (ADR-0083 point 6), so it fails once one
     is no longer served.
   - `make release` ends the notes with "Earlier version": the disk image of the release before it on its channel, under
     `OSMATES_DOWNLOADS`, which `appcast.sh earlier` reads from the fetched feed (for the default channel its newest
     item without a channel, for beta its newest item), and the guide's way back. The first release has none.
   - The guide's way back: read the Changed section of the version you leave (point 9); turn off automatic downloads
     in Settings > Updates, or Sparkle installs the newer version again, without asking, when the earlier one quits;
     download the earlier disk image and drag its OSMates over the one in Applications, which finishes as an update
     does (ADR-0093); revert each machine to "Before OSMates <newer version>" and start it; skip the newer version when
     Sparkle offers it. A revert under the newer version runs the machine on the newer version again.
9. **Going back and formats.** A build that starts a machine a newer version ran saves it as "Before OSMates <older
   version>". A revert records the running build, so a machine reverted to "Before OSMates <N>" takes no second
   snapshot at its next start. From the first release on:
   - a change to `config.json` that the release before can read and rewrite without harm, an added optional key whose
     absence means what the machine did before it, keeps `MachineConfiguration`'s version;
   - any other change takes a new version with its migration (ADR-0014 point 4); the release before leaves those
     machines out of its library, untouched, and the release's text says under Changed that machines it starts no
     longer open in earlier versions;
   - a snapshot's manifest changes only by optional keys and new origins, which an earlier build leaves out of its
     listing and keeps on disk.

   Every release reads `beforeUpdate` and `lastBuild`, since this lands before the first.
10. **Layers.** Domain: `SnapshotOrigin.beforeUpdate`, `MachineConfiguration.lastBuild` and `buildBefore(_:)`,
    `AppBuild.isIdentical(to:)`, `SnapshotPolicy.prunable`. Application: `MachineLibrary` records the build;
    `VirtualMachineSupervisor.startMachine` plans the start, decides and takes the snapshot. `osmatesd`'s composition
    gives `MachineLibrary` the build it gives the supervisor. The words are the MCP toolbox's, the app's and the
    CLI's; the earlier release is `appcast.sh`'s.

## Not chosen

- The app's signature as the trigger: every development rebuild would save each kept machine at its next start and
  pay APFS's separation and pruning, and releases differ by version anyway.
- The engine revision and each agent's SHA-256: a Linux machine would miss changes to its seed and its device
  configuration, which would need a second revision beside the engine's.
- Comparing firmware: an engine machine's is copied into its bundle once, and a Virtualization machine's is macOS'.
- A switch in the snapshot policy: a person who turns it off has no way back from a release that breaks a machine,
  and a new field of `snapshotPolicy` needs every bundle edited by hand, the Windows test base included.
- Starting without the snapshot when it fails: the owner's rule for undo points. Its room is the start's, so room
  alone never stops a start that would have run.
- One snapshot for an agent's start: it would tie the session's retention and the policy's to one record.
- Saving every machine when a new `osmatesd` starts: machines that never start again would pay for it.
- A snapshot with memory of each running machine before the drain: the drain saves memory already, and an outdated
  `osmatesd` takes nothing new.
- A snapshot before a revert boots, or of an `osmates run` clone: their state is a snapshot or a source already.
- Every version in the appcast: Sparkle needs the newest, and the bucket keeps the rest.
- The newest item of the whole feed as the earlier version: a stable release after a beta would send stable users to
  a beta build that their channel never offered them.
- A switch in `make release` that leaves the way back out of a release's notes: the format rule exists so that no
  release needs it, and the guide's first step covers one that breaks it.

## Consequences

- Each library machine's first start on a new version takes a snapshot first and, on a disk in many pieces, waits for
  APFS's separation before the guest runs: seconds, up to about 20 for a Windows disk used for months.
- An agent's first start of a machine on a new version takes two snapshots of the same disk, which share their blocks.
- Each update adds a snapshot per machine that grows as the machine writes; the default keep leaves the last 5.
- Rebuilds of one version save nothing; `make update-variant`'s patch 99 and every release are other versions.
- A start can fail for its snapshot alone, with the reason.
- An earlier release's disk image stays at its URL; its appcast item goes once 3 newer ones of its branch exist.
- A key a newer version added is lost when an earlier one rewrites the configuration; by point 9 its absence means
  what the machine did before it.
- This lands before the first release on the feed, as ADR-0093's bootstrap does.
