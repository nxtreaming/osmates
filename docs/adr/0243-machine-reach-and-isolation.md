---
status: accepted
date: 2026-12-08
---

# ADR-0243: One place says what a machine reaches past its disks, and the person isolates it with one command

- Builds on [ADR-0043](0043-shared-folders.md) for shares and drag and drop, [ADR-0045](0045-clipboard.md) for the
  clipboard, [ADR-0084](0084-port-forwards-through-the-guest-agent.md) for forwards,
  [ADR-0086](0086-worker-enforces-network-egress-policy.md) for network access,
  [ADR-0160](0160-proxy-credentials.md) for credentials,
  [ADR-0191](0191-usb-devices-of-the-mac-in-virtualization-machines.md) for USB devices and
  [ADR-0077](0077-agent-permissions-approvals-and-leases.md) for agents' grants.

## Context

- What crosses a machine's boundary is set in different places: shares and the clipboard in Sharing, network access
  and forwards in Network, USB devices in USB, credentials and agents in Agents, each with its own command. Drag and
  drop had no switch per machine, only the organization's `AllowDragAndDrop` (ADR-0195).
- People asked for one place that says what a machine reaches: shares, the clipboard, the network, credentials,
  sign-ins. One asked for a switch that turns off everything a clone made for an agent shares with the host. The agent
  sandbox preset gives a new clone that (ADR-0082 point 12); a machine that exists had nothing like it.
- Each part already changes while a machine runs, through its own request: the clipboard, shares and forwards in the
  worker, a USB device's detach, and network access, which `blocked` takes off at once on either path (ADR-0086
  decision 4).

## Decision

1. **The reach.** `MachineReach`, from a library machine's settings: its shares and whether each is read only, its
   clipboard where the guest shares one, drag and drop on Windows and macOS, its network access's mode and the
   number of rules of an allowlist, the credentials whose grant is active, the USB devices it remembers, its port
   forwards, and the clients that may act on it with their scopes: the grants that give scopes now and what making it
   gave its creator. `MachineInfo.reach` carries it. It is isolated with no share, no USB device, no forward, the
   clipboard and drag and drop off, and a network that isn't open; it reaches nothing when, isolated, its network is
   blocked and no credential is granted.
2. **Where it shows.** Machine Settings' General pane, in a What It Reaches section with Isolate…, and `vm info` and
   `vm_info`: "What dev reaches past its disks:" and a line a part, or one line when it reaches nothing. What an agent
   reads, in `vm_info` and in the answer to a change it makes, has no agents: other clients' grants are the person's
   to read (ADR-0077 point 11).
3. **Drag and drop per machine.** `dragAndDrop` in a machine's configuration and spec: absent is on, and only off is
   written. `MachineSettingChange.dragAndDrop` applies at once; on is only for Windows and macOS guests, and the
   organization's `AllowDragAndDrop` refuses it. While it is off the worker refuses a drop on the window and carries
   nothing dragged off it, without an alert. The Sharing pane has a Drag and Drop switch, and `vm set` has
   `--[no-]drag-and-drop`. A clone with the agent sandbox preset has it off, and turning it on is refused as the
   sandbox's clipboard is (ADR-0082 point 12).
4. **Isolation.** `isolate(machine:network:)`, the app's, the command line's and a worker's for the person, never an
   agent's. osmatesd takes a library machine's parts in this order, each through the change the person makes it with,
   so a running machine's worker applies it first and the configuration records it:
   - network access `blocked`, or the allowlist kept with `keep-allowlist`; an open machine has no allowlist to keep,
     and the request is refused before anything changes;
   - its forwards removed, its USB devices detached and forgotten;
   - the clipboard off, drag and drop off, its shares removed.

   A part that fails leaves the others going, and the report names it with why. A part that applies only once OSMates
   restarts the machine is named so; blocking applies at once on either path, so none does now. Credentials stay
   granted, agents keep their grants and a lease goes on. A machine from a spec file and a template are refused.
5. **Where the person isolates.** `osmates vm isolate <vm> [--keep-allowlist] [--json]`; Isolate… in the library's
   Machine menu, the machine window's Machine menu and Machine Settings. One alert asks "Isolate “dev”?", with Isolate
   as the default, Keep Allowed Destinations for a machine with an allowlist, and Cancel.
6. **The trail.** One `isolate` line with the network choice. The machine's events say each change as it applies.
7. **Back on.** Each part, by hand, in its pane or with its command.

## Consequences

- One look answers what a machine can touch on the Mac and beyond, in the app, the command line and an agent's view.
- A running guest loses its shares' mounts and its forwarded ports at once, and on the direct path its link
  (ADR-0086 decision 4); programs using them see errors.
- A forgotten USB device is attached again by hand.
- The trail has one line for an isolation rather than one per part.
- `MachineReach` is a library machine's; a spec file's run shows none.

## Alternatives

- Each client composing the isolation from the existing requests: three clients would order and report it apart, and
  the trail would have no isolation line.
- A `MachineSettingChange.isolate`: network access settles its revision first and USB devices have requests of their
  own, so the worker would need one more path for parts it already serves.
- Revoking credentials and agents' grants as well: a blocked network keeps credentials from being used, and grants say
  which clients may act on the machine, not what the guest reaches.
- Drag and drop under the clipboard's setting: the organization's keys already tell the two apart.
