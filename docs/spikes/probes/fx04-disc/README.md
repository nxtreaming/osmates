# Probe FX-04 V1

What [ADR-0152](../../../adr/0152-a-disc-goes-in-and-out-while-the-machine-runs.md) point 4 rests on, and Apple does
not document: whether Virtualization.framework attaches and detaches a `VZUSBMassStorageDevice` on an explicit
`VZXHCIControllerConfiguration` while a Linux or macOS machine runs, and which configurations load memory saved with a
disc attached, detached or changed. It is evidence, not product code, and is kept as it was run.

`fx04-disc.swift` boots a library machine's bundle, or restores a save and resumes it, and then answers the lines it
finds in `<work>/cmd`: `attach`, `detach`, `list`, `save`, `sh` through the guest agent's vsock port, `stop`. A disc is
always an APFS clone of the named ISO in `<work>/discs`, as the worker hands the framework one. A macOS bundle without
a machine identifier gets a new one.

```sh
swiftc -O -o fx04-disc fx04-disc.swift -framework Virtualization
codesign -s - -f --entitlements ent.plist fx04-disc
./fx04-disc config <bundle> [display] [disc=<iso>:<uuid>]
./fx04-disc run <bundle> <work> [display] [noxhci] [disc=<iso>:<uuid>] [restore=<file>] [reattach=<iso>:<uuid>]
```

Run it on a shut-down library machine OSMates does not run meanwhile. The runs of 2026-11-04 on a Debian 13 machine,
with and without a display, and on a clone of the macOS base, and their outcomes, are ADR-0152's V1 table.
