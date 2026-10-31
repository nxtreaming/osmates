# ADR-0019: macOS guests get the agent as an installer package on a shared folder

- Status: accepted. Points 2 and 4 are amended by [ADR-0040](0040-guest-agent-updates-itself.md). Points 3 and 4
  are amended by [ADR-0080](0080-a-new-macos-machine-installs-its-guest-agent-in-its-creation.md): the share also
  carries the agent's binary, and OSMates installs the package in a machine of macOS 27 or later during its
  creation; a person installs it only in an older one. The consequence on releases is amended by
  [ADR-0083](0083-notarized-releases-and-sparkle-updates.md): a release signs the package with Developer ID
  Installer as it builds it, and notarizes it inside the disk image. Point 2 and the consequence on accessibility
  are amended by [ADR-0081](0081-macos-accessibility-tree.md): the package installs
  `/Library/Application Support/OSMates/OSMates Agent.app`, whose executable both the LaunchDaemon and the LaunchAgent
  `com.osmates.agent.session` run, and that app reads the accessibility tree once a person allows it.
  [ADR-0088](0088-a-stopped-machines-disk-grows-and-its-guests-volume-with-it.md) adds `disk/grow`, which grows the boot
  volume's APFS container with `diskutil apfs resizeContainer`.
  Point 3 is amended by [ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md): a machine
  gets the tools share only at a cold boot whose last run saw no answer from its agent, and a resume or a revert to
  memory keeps what its run had.
  Amended by [ADR-0131](0131-programs-in-a-guest-may-ask-for-their-machines-snapshots-reverts-and-restarts.md): the
  package links `/usr/local/bin/osmates-agent` to the agent, so programs find `osmates-agent host` on the path.
  Since [ADR-0081](0081-macos-accessibility-tree.md) the agent is
  `/Library/Application Support/OSMates/OSMates Agent.app/Contents/MacOS/osmates-agent`, not the path in point 2.
- Date: 2026-10-08
- Evidence: `IntegrationTests.MacOS` (opt-in), the agent's tests on macOS

## Context

The guest agent (ADR-0016) runs in Linux guests, which cloud-init sets up. A macOS guest has no such step: its
first boot only creates an account (ADR-0017). Research §3.1 lists the documented ways to put files into a macOS
guest: Remote Login and SSH, or a VirtioFS share with `macOSGuestAutomountTag`, which macOS mounts at
`/Volumes/My Shared Files` by itself. Something in the guest still has to install what the share carries, as with
other virtualization products' guest tools.

A macOS guest has vsock too, and like Linux it lets only root listen on a port below 1024.

## Decision

1. **Agent.** The same Rust agent builds for `aarch64-apple-darwin`. It listens on vsock port 1023 as root and
   accepts the host only. `guest/info` names the system from `kern.osproductversion`.
2. **Package.** The build signs the agent with the app's identity, with the hardened runtime, and packages it with
   `pkgbuild` as `OSMates Agent.pkg`. The package installs:
   - `/Library/Application Support/OSMates/osmates-agent`;
   - the LaunchDaemon `com.osmates.agent`, which keeps the agent running and logs to `/var/log/osmates-agent.log`.

   Its postinstall script bootstraps the daemon.
3. **Delivery.** The app carries the package in `Contents/Resources/MacGuestTools`. Every macOS machine gets that
   folder as a read-only VirtioFS share with the automount tag.
4. **Installation.** Someone installs the package once in the guest: a person or an agent through the screen,
   or `sudo installer` over Remote Login. OSMates does not type it into the guest.
5. **Host.** macOS machines use the agent like Linux ones: guest requests wait for it, and a restore from memory sets
   the clock.

## Consequences

- After the one installation, `vm exec`, `vm copy`, `vm info` and the MCP tools work in macOS guests, as root or as
  the account.
- Until then, guest requests wait a minute and say where the installer is.
- A release signs the agent and the package with Developer ID, and notarises the package; development builds sign
  with the development identity, or ad hoc without one.
- GUI and accessibility features, which need TCC permissions, need an app rather than this daemon later.
