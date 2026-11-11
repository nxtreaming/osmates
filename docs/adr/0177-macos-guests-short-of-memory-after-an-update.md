---
status: proposed
date: 2026-11-11
---

# ADR-0177: A macOS guest that can use less than half of its memory says so, with Apple's bug and the ways out

## Context

- Some updates installed inside a macOS guest (14.8.9, 15.8, 15.8.1 and 26.7.x) leave it about 1.75 GB of usable
  memory, whatever the machine has ([known issues](../guide/known-issues.md)). The update writes new firmware for the
  virtual machine into its auxiliary storage. Apple fixed it on hosts from 27.2 (26B123) with guests 26.7.2 and 15.8.2,
  firmware `mBoot-20457.41.3`; a guest that was never updated can still meet it once.
- macOS reports the memory it can use as the `hw.memsize_usable` sysctl, a 64-bit count of bytes, and the memory the
  machine has as `hw.memsize`. On this Mac (macOS 27.0.1, 24 GiB) `hw.memsize_usable` is 25,216,040,960 bytes of
  25,769,803,776.
- The macOS agent answers `session/state` at every heartbeat, which the worker reads
  ([ADR-0071](0071-guest-programs-outlive-a-silent-agent.md)). A guest is untrusted
  ([ADR-0102](0102-guest-content-is-marked-and-bounded.md)).
- [ADR-0133](0133-macos-snapshots-before-os-updates.md) saves a macOS machine while Software Update offers an update and
  before Update macOS… installs one, and its record keeps the newest save from the version before as the way back. A
  revert puts the auxiliary storage back with the disk. Apple documents `VZMacOSInstaller` only for a new machine.
- The auxiliary storage's format is Apple's and undocumented.

## Decision

1. **The report.** The macOS agent adds `usableMemory` to `session/state`, `hw.memsize_usable` read with
   `sysctlbyname`, only as a whole 64-bit value above zero; it leaves the field out otherwise, and agents of other
   systems never send it. The host takes a positive integer that fits 64 bits; zero or anything else closes the
   connection.
2. **The rule.** `MacOSMemoryShortfall` holds the usable and configured bytes when the usable is below half of the
   machine's memory, else there is none. Only a macOS machine's report is read.
3. **The event.** The worker records `macOSMemoryShort` once a connection, so each boot of a guest the update left says
   it again: "macOS can use only 1.8 GiB of its 8 GiB of memory, Apple's bug after a macOS update inside the machine:
   revert to a snapshot from before the update, or make a new machine from a restore image (IPSW)". It is not audited:
   it is the guest's claim and changes nothing.
4. **`vm info` and `vm_info`.** While the agent says so, one line: "macOS in <machine> can use only 1.8 GiB of its 8 GiB
   of memory. This is Apple's bug after a macOS update inside the machine. Revert to snapshot "<name>" (<id>), or make a
   new machine from a restore image (IPSW)." The snapshot is the macOS record's way back while it exists, else the
   newest save before an update from another version than the running one, else the words say "a snapshot from before
   the update". `vm_info`'s structured content has the number in the agent's session.
5. **The machine window.** An accessory under the toolbar, a warning symbol in multicolor and the sentence "macOS can
   use only <usable> of this machine’s <memory> of memory. This is Apple’s bug after a macOS update inside the
   machine. Revert to a snapshot from before the update, or make a new machine from a restore image.", the sizes as
   the app writes memory, with Show Snapshots, which opens the library's Snapshots view of the machine. It shows while
   the machine runs and goes when it stops.
6. **Nothing else.** OSMates never reads or changes the auxiliary storage, never reverts or reinstalls by itself and
   sends no notification: the person chooses the way out.

## Consequences

- A person who updated inside the guest learns why it is slow from the window, the events and `vm info`, with the
  snapshot to revert to.
- A macOS 27 guest, and any guest with half its memory or more, says nothing.
- A lying guest can make the notice appear with a number of its own choosing; it can do as much by using the memory.
- A stopped machine says nothing until it starts: the guest reports at each boot.

## Alternatives

- Reading the auxiliary storage's firmware version: its format is not documented.
- Comparing with `hw.memsize`: the machine's configured memory is the host's own number and needs no guest's.
- A threshold below the configured memory by a fixed amount: this Mac's macOS reports about 550 MB less than it has,
  and a guest's share may differ; half separates the bug's 1.75 GB from any normal guest of 4 GiB or more.
- A notification: the window, the events and `vm info` reach the person and agents while it matters, and the bug comes
  with each boot.
- Reinstalling over the machine: Apple documents `VZMacOSInstaller` for a new machine only (ADR-0133 point 8).

Tests: `session::tests::session_state_reports_the_usable_memory`, `session::tests::describes_the_screen`,
`GuestAgentClientMemoryTests`, `MacOSMemoryTests`, `VirtualMachineRunnerTests.aMacOSGuestShortOfMemorySaysItOnceAConnection`,
`VirtualMachineRunnerTests.aMacOSGuestWithHalfOrMoreSaysNothing`, `VirtualMachineRunnerTests.aLinuxGuestIsNotHeard`,
`VirtualMachineToolboxTests.vmInfoSaysAGuestShortOfMemoryAndTheWayBack`,
`MachineWindowScreenshots.memoryAccessoryWhileTheGuestIsShortOfMemory`.
