---
status: accepted
date: 2026-10-08
---

# ADR-0028: Windows guests run the agent as a service over a USB serial port

## Context

The guest agent ([ADR-0016](0016-guest-agent.md)) answers the host over vsock, which Virtualization.framework gives
its machines. Windows machines run on the Hypervisor.framework engine ([ADR-0024](0024-windows-machines.md)), and
Windows has no driver for virtio's socket device. It has one for USB serial ports of the CDC Abstract Control Model,
`usbser.sys`, which it loads for any device of class 02h and subclass 02h (Microsoft's USB Serial Driver page);
Linux has `cdc_acm`. The engine's xHCI controller already has bulk and interrupt endpoints.

A serial line has no connections, but V.24 has signals for both ends: DTR says the terminal is ready, and DCD and DSR
say the line is up. CDC carries them as SetControlLineState and SerialState (PSTN 1.2, 6.3.12 and 6.5.4).

Rust's `aarch64-pc-windows-gnullvm` target builds Windows on Arm programs without Microsoft's C runtime libraries;
Rust's platform notes name llvm-mingw as its toolchain. `windows-sys` is Microsoft's crate of Win32 declarations.

## Decision

1. **Port.** Every machine on the engine has a USB serial port, `1209:0005`, on the root hub port after the network
   adapter: a communications interface (02h/02h/00h) with Header, Call Management (none), Abstract Control
   Management (line coding, control lines, serial state) and Union descriptors and an interrupt endpoint, and a data
   interface with a bulk pair, joined by an interface association. It keeps the line coding the guest sets, takes
   encapsulated commands and has no response to them, and has no break.
2. **Connection.** The host end is a stream socket. The worker gets a connection only while the guest keeps DTR high
   after having lowered it since the last one: the port then raises DCD and DSR, and carries bytes both ways, at most
   1 MiB waiting in either direction. The connection ends when the host closes its end, the guest lowers DTR, or the
   device resets; the port drops DCD and DSR, and discards what either end had not read. While there is no
   connection, what the guest sends goes nowhere.
3. **Agent.** The agent builds for Windows on Arm with llvm-mingw 20260922, which `scripts/build/fetch-llvm-mingw.sh`
   fetches and checks, a static C runtime, and `windows-sys`. It runs as the service `OSMatesAgent` under
   LocalSystem from `C:\Program Files\OSMates`, started automatically and again 5 seconds after a failure. It finds
   the port among the COM port interfaces by the device's IDs, raises DTR, waits for DCD, and serves the protocol of
   ADR-0016 until DCD drops; then it lowers DTR once no response is being written, and waits again.
4. **Methods.** The same five. `exec` runs as LocalSystem, with the service's environment and the request's
   variables, in `C:\` unless the request names a directory, in a job object that a timeout terminates; it refuses
   another account, which would need its password. `file/write` leaves out the POSIX mode and refuses an owning account.
   `guest/info` reads the name, the version from the registry, and every adapter's addresses but loopback and IPv6
   link-local ones. `clock/set` enables the system time privilege and sets the time in UTC.
5. **Paths.** The host takes POSIX absolute paths and Windows ones on a drive or a share; the agent refuses a path
   its own system does not take as absolute. `vm copy` splits Windows paths at either slash.
6. **Installation.** The app carries the agent as `Contents/Resources/osmates-agent-windows-arm64.exe`. The library
   puts it on a Windows machine's answer disc, and the answer file's first logon commands run its `install`, which
   copies it to Program Files, creates or stops the service, and starts it. The same command updates an agent. Its
   `display` command, the next one, sets Windows' displays ([ADR-0030](0030-virtio-gpu.md)).

## Consequences

- `vm exec`, `vm copy`, `vm info`, `vm start --wait agent` and the MCP tools work with Windows machines from the
  library. The agent answers about 10 seconds after the machine starts, before anyone logs in.
- A command answers in about 85 ms. A file comes out of the guest at about 50 MB/s and goes in at about 4 MB/s.
- Building OSMates downloads llvm-mingw, about 130 MB, once.
- A machine keeps the agent it was installed with until something runs `install` with a newer one.
- Commands in Windows run as LocalSystem, in session 0, without the logged-in user's desktop.

## Alternatives

An evaluation measured `windows-service` 0.8.1 for the service control manager part of `service.rs` on 2026-11-02 and kept `service.rs`. The crate takes `windows-sys` 0.61, as the agent does, but adds three crates (`windows-service`, `bitflags`, `widestring`; 24,064 lines of source) to replace about 130 of about 440 lines, and lacks two things [ADR-0040](0040-guest-agent-updates-itself.md) point 8's restore uses: a reader for the service's description, and a way to set back the command it read, which `change_config` quotes again.

## Amendments

- Point 6 and the consequence that a machine keeps its agent are amended by [ADR-0040](0040-guest-agent-updates-itself.md): the host updates
  the guest agent automatically when its build differs.
- Point 4 and the consequence that commands run as LocalSystem in session 0 are amended by [ADR-0041](0041-programs-on-the-users-desktop.md):
  commands may run on the signed-in user's desktop.
- Point 1 is amended by [ADR-0042](0042-virtio-net.md): the serial port is always on root hub port 3.
- Points 1 and 3 are amended by [ADR-0057](0057-device-ids.md): the port's IDs are in its table and may change, and the agent
  finds the port by its product string, `OSMates Serial Port`.
- Point 2 is amended by [ADR-0064](0064-hypervisor-memory-and-suspend.md): a restored serial port has no connection and tells the guest that DCD
  and DSR dropped.
- [ADR-0088](0088-growing-machine-disks-and-guest-volumes.md) adds `disk/grow`, which makes WinRE's partition again at the disk's end as KB5028997 does
  and extends C:.
- Point 3 is amended by [ADR-0089](0089-windows-agent-versioning-and-signing.md): the agent carries a version resource that llvm-mingw's `windres`
  compiles.
- Amended by [ADR-0131](0131-guest-initiated-snapshots-reverts-and-restarts.md): `install` puts the agent's folder on the machine's `Path`, and the
  service serves `\\.\pipe\osmates-agent-host` for `osmates-agent host`.
- Point 1 is amended by [ADR-0187](0187-linux-on-the-engine.md): the port stays on every engine machine, but a
  Linux guest's agent answers on the engine's virtio socket device, which Windows has no driver for.

Tests: `IntegrationTests.Windows`, `USBSerialPortTests`, `GuestFileTests`, `FileMachineStoreTests`, `WindowsAnswerFileTests`, `osmates-agent tests`.
