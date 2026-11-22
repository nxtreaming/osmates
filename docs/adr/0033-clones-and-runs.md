---
status: accepted
date: 2026-10-08
---

# ADR-0033: Clones get a new identity, may be ephemeral and owned, and serve throwaway runs

## Context

An agent that may break a machine should work on a copy, and a copy nobody deletes fills the disk. A copy that
keeps its source's addresses collides with it on the network.

## Decision

1. **Source.** A clone is made from a machine or from one of its snapshots. The disks, the variable store, the
   auxiliary storage and the TPM state are copied with APFS clones, so a copy costs no space until it changes.
2. **Running source.** A running machine's disks are copied as for a snapshot without memory: after its agent
   has flushed the guest's disks (ADR-0032), with its vCPUs paused.
3. **Identity.** A clone gets a new identifier, a new name (a name in use is refused), a new MAC address and a new
   machine identifier, which is not copied and is made on its first boot. It keeps the system, the account and the
   password. Its origin, the source and the snapshot, is recorded.
4. **Linux.** The seed is written again for the clone, with a new instance, so cloud-init sets the host name.
   The seed asks for `dhcp-identifier: mac`, so a clone gets a lease of its own.
5. **Ephemeral.** A machine marked ephemeral is deleted when it stops. A daemon that restarts deletes the stopped
   ephemeral machines it finds, after the time workers have to rejoin.
6. **Controlling process.** A machine may have a controlling process, a host process by its identifier and start time. The daemon watches
   the process and stops the machine when it exits. `bind_to_session` makes the MCP server process the controlling process;
   `--owner-pid` names another.
7. **Runs.** `DisposableRun` clones a machine as ephemeral, starts it, waits for its agent, copies files in, runs
   one command with its output in the job (ADR-0031), copies files out, and stops the clone. The clone is stopped
   whether the command failed, the copy failed or the job was cancelled. `osmates run` exits with the command's
   exit code; `vm_run` reports it.

## Consequences

- A clone of a running Debian machine takes under a second and boots with its own host name and address.
- systemd's `/etc/machine-id` stays the source's. A guest that needs its own regenerates it.
- The engine gives a Windows machine no SMBIOS tables yet, so a clone's identity there is its MAC
  address and its disks' namespace identifiers.
- A clone shares disk blocks with its source until either changes them.

## Amendments

- Its third consequence is amended by [ADR-0039](0039-hypervisor-smbios.md): Windows machines have SMBIOS tables and distinct clone
  identities.
- Point 7 is amended by [ADR-0041](0041-programs-on-the-users-desktop.md): a desktop run waits for sign-in and copies files for the account
  running its program.
- Points 3 and 7 are amended by [ADR-0045](0045-clipboard.md): a CLI clone keeps its source's clipboard setting; MCP clones and throwaway runs have it off.
- Points 3 and 7 are amended by [ADR-0043](0043-shared-folders.md): a clone keeps its source's shares, and a throwaway run has
  none.
- Points 2 and 5 are amended by [ADR-0053](0053-disk-image-cloning-and-compaction.md): a running source's copy gets its own data inside the pause,
  and a deleted clone leaves through the library's trash.
- Point 5 is amended by [ADR-0060](0060-stops-wait-for-windows-servicing.md): the stop of an ephemeral machine is forced once it outlasts ADR-0049's
  old bound.
- Point 3 is amended by [ADR-0064](0064-hypervisor-memory-and-suspend.md): a clone of a Windows machine gets a new VM generation.
- Point 1 is amended by [ADR-0065](0065-windows-clock-keeps-local-time.md): a clone also copies the real-time clock's file.
- Points 1, 2 and 7 are amended by [ADR-0073](0073-guest-disk-space-and-kernel-faults.md): osmatesd refuses a clone, also a throwaway run's, and the
  run's start while the library's volume has less than 6 GiB free.
- Point 7 is amended by [ADR-0077](0077-agent-permissions-approvals-and-leases.md): an agent's clone has no shares and its clipboard off, and is the
  agent's.
- Points 5 and 7 are also amended by [ADR-0079](0079-snapshots-and-machine-settings.md): an ephemeral clone and a throwaway run take no automatic
  snapshot, another clone keeps its source's snapshot policy, and a clone is checked against the host's
  limits.
- Points 5 and 7 are amended by [ADR-0082](0082-workspaces-and-shares-on-virtualization.md): an ephemeral machine whose workspace's diff was not taken is
  kept until it is, and a throwaway run can take a workspace in and its diff out.
- Points 3 and 7 are amended by [ADR-0084](0084-port-forwards-through-the-guest-agent.md): a clone and a throwaway run get no forwards, and `vm clone`
  says so.
- Point 7 is amended by [ADR-0085](0085-the-agents-pointer-and-taking-control.md): a run's clone the person has taken from the agent stays until they
  give control back, close its window or stop it, or the agent's session ends while the window does not
  show.
- Points 1, 5 and 7 are amended by [ADR-0094](0094-snapshots-before-machine-version-changes.md): a clone of a machine keeps its source's `lastBuild`, a
  clone of a snapshot has the build that made it and an ephemeral clone has none, and an ephemeral machine
  and a throwaway run are never saved before a start on another version of OSMates.
- Point 3 is amended by [ADR-0096](0096-machines-keep-their-processor-model.md): a clone and a throwaway run keep their source's processor, which the
  UUID and serial number tell apart.
- Points 5 and 7 are amended by [ADR-0098](0098-persistent-audit-trail-with-hash-chains.md): what an ephemeral machine and a throwaway run did stays in the
  audit trail after they are deleted.
- Points 3, 5 and 7 are amended by [ADR-0101](0101-recording-and-exporting-agent-sessions.md): a clone keeps its source's recording setting, which only a
  preset sets otherwise, and the recording of an ephemeral machine or a throwaway run outlives it.
- Points 5 to 7 are amended by [ADR-0124](0124-machine-listing-storage-accounting-and-backups.md): a controlling process that ended while `osmatesd` was away
  stops its machine once its worker rejoins or a worker of another build shows it, and a throwaway run's
  clone is owned by the `osmatesd` that runs it.
- Point 3 is amended by [ADR-0114](0114-windows-driver-updates-and-display-recovery.md): a clone keeps its source's driver record, one of a snapshot the
  snapshot's, and a Windows clone's result says it needs a license of its own.
- Point 3 is amended by [ADR-0132](0132-macos-hardware-compatibility-and-icloud-identity.md): `vm clone` and `vm_clone` of a macOS machine that is not ephemeral
  say that iCloud in the clone may ask for the Apple Account again.
- Point 6 is amended by [ADR-0143](0143-agent-commands-share-mcp-sessions.md): `bind_to_session` makes the agent's session's process the controlling
  process, which `osmatesd` sets; only the person names a pid.
- Point 3 is amended by [ADR-0086](0086-worker-enforces-network-egress-policy.md) on 2026-11-03: a clone and a throwaway run keep their source's network
  access, and an agent's clone may only narrow it.
- Point 1 is amended by [ADR-0147](0147-importing-machines-and-exporting-disks.md) on 2026-11-03: a clone copies every disk an import brought; a clone of
  an imported Linux machine is a plain Linux machine with a seed, whose account takes the default name when
  the import named none.
- Point 6 is amended by [ADR-0150](0150-local-mcp-over-authenticated-http.md) on 2026-11-04: `bind_to_session` is refused to a session over HTTP, which
  has no process for its clone to end with.
- Point 6 is amended by [ADR-0151](0151-mac-pairing-and-remote-machine-control.md) on 2026-11-04: a paired Mac's session binds no clone either.
- Point 4 is amended by [ADR-0156](0156-omarchy-installs-from-its-signed-iso.md) on 2026-11-09: a clone of an Omarchy machine, which has no
  cloud-init, takes its host name through its agent at the agent's first answer.
- Point 3 is amended by [ADR-0082](0082-workspaces-and-shares-on-virtualization.md) point 12 on 2026-11-09: an agent sandbox takes a network access of its own, never
  open, and its guest's idle display and lock timers are turned off when its agent connects.
- Amended by [ADR-0160](0160-proxy-credentials.md) on 2026-11-09: a clone, a throwaway run's too, keeps only the
  credential grants made for clones, with their placeholders and ends, whoever makes it.
- Points 1 and 3 are amended by [ADR-0161](0161-templates-for-new-machines.md) on 2026-11-09: a clone's source may be a
  template, which never starts or changes; the clone is a machine whose origin records the template as it was then.
- Point 7 is amended by [ADR-0162](0162-template-for-agents.md) on 2026-11-09: a run, and a clone, that names no
  machine takes the template for agents, which a run or clone job makes first when there is none.
- Point 3 is amended by [ADR-0176](0176-macos-clones-that-keep-the-machine-identifier.md) on 2026-11-11: a macOS clone
  keeps its source's machine identifier when asked, so Xcode's provisioning UDID stays, and only one machine with that
  identifier runs at a time.
- Point 7 is amended by [ADR-0184](0184-ci-jobs-in-throwaway-clones.md) on 2026-11-12: a CI runner pool's slot is a
  throwaway run whose clone it names, and whose program gets GitHub's runner configuration once the clone's agent
  answers; a GitLab job's clone is ephemeral, with GitLab Runner's process as its controlling process.
- Point 7 is amended on 2026-11-19: a run's job ends once its clone has stopped and left the library, or is kept with
  its workspace or for the person, so `osmates run` exits with the clone gone. A loop of runs on a macOS machine had a
  run refused while two earlier clones still shut down and held both macOS places
  ([ADR-0104](0104-shared-errors-and-recovery-actions.md)). A clone still there once its forced stop
  ([ADR-0060](0060-stops-wait-for-windows-servicing.md)) and its worker's exit are past their bounds is the delete
  step's problem, and the job keeps the program's result. A cancelled run does not wait for its clone.
- Point 7 is amended on 2026-11-22: a run's clone is turned off at once, as by a forced stop, since nothing of its
  guest is kept; one whose stop takes its workspace's diff, or whose worker has not checked in, stops as before. The
  exit still waits for the delete, so the next run finds the clone's place free. On the template for agents the stop
  went from a median 2.72 s of each run to 0.11 s, over 20 runs of each build
  ([ADR-0162](0162-template-for-agents.md)).

Tests: `MachineLibraryTests`, `VirtualMachineSupervisorTests`, `JobQueueTests`, `IntegrationTests.AgentCore`, `clonesRunningMachines`, `runsInAThrowawayClone`, `DisposableRunDiscardTests`, `JobQueueTests.aRefusedPowerOffEndsTheWorkerAndKeepsTheAgentsWordsOut`, `JobQueueWorkspaceTests.deletesTheCloneWhenItsStopTakesTheDiff`.
