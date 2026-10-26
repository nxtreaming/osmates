# Spike S2: one worker app instance per VM

- Date: 2026-10-06
- Host: macOS 27.0 (26A428), Apple M4 Pro, Xcode 27.1
- Build: Debug, signed with Apple Development (team D7HJ5TFYCU), hardened runtime
- Repeatable check: `IntegrationTests.MultiInstanceWorker` in `Packages/OSMatesKit/Tests/OSMatesIntegrationTests`,
  run by `make integration`; the tests that need two machines running run only with `OSMATES_TWO_GUESTS=1`
- Decision: [ADR-0009](../adr/0009-per-vm-dock-identity.md)

## Question

ADR-0005 runs each VM in its own instance of `OSMatesWorker.app`, launched with
`NSWorkspace.OpenConfiguration.createsNewApplicationInstance`. Does that give each VM:

- its own process, Dock tile and system label;
- crash isolation, so that a worker crash affects only its own VM;
- a correct state in `osmatesd` when a worker dies without reporting?

## Results

| Check | Result |
|---|---|
| Three VMs started with `osmates vm start`, each launched by `osmatesd` | Three LaunchServices instances of `com.osmates.OSMates.Worker`, each with its own ASN and process |
| System label | Each VM has its own `com.apple.Virtualization.VirtualMachine` XPC service, shown as "Virtual Machine Service for OSMates Worker (\<label\>)" from `VZVirtualMachineConfiguration.label` (macOS 27) |
| Dock | Each instance is a regular app with its own tile. `NSApp.applicationIconImage` gives each its own icon (initials on a colour derived from the VM identifier) |
| Dock name | **All instances have the same name** (the bundle's display name, now "OSMates"). There is no public API to rename one running instance |
| `kill -9` on one worker | Its Virtualization service exits with it; the other two VMs keep running and answering HTTP |
| Daemon view of the killed VM | `osmatesd` reports it as `failed` ("The worker exited without reporting a final state."), found by checking the worker's process identifier |
| Per-VM networks | Each worker-owned default network got its own subnet (192.168.64/65/66.0/24), so VMs are isolated from each other by default |

USB passthrough routing between worker instances was not tested. It needs the AccessoryAccess capability in a
provisioning profile, a physical device and the user's consent in the menu extra, so it stays open for a
follow-up with hardware.

## Conclusions

1. **Go: one worker instance per VM works as ADR-0005 intends.** Process, Virtualization service, Dock tile and
   failure are all per VM.
2. Only the Dock icon can differ between instances, not the name. The alternatives are to write one app bundle per
   VM at run time and sign it ad hoc or re-sign it, or to run fewer processes. The first conflicts
   with ADR-0002, because it depends on undocumented Dock and LaunchServices behaviour for generated bundles and
   on signing at run time. See ADR-0009.
3. The pid check in `osmatesd` is enough to detect a dead worker while the daemon runs. Recovery after a daemon
   restart is spike S3b's job.
