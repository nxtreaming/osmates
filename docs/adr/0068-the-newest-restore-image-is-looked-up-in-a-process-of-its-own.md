# ADR-0068: The newest restore image is looked up in a process of its own

- Status: accepted. Found while verifying roadmap FX-30. Amends point 1 of [ADR-0017](0017-macos-machines.md):
  `osmatesd` looks `VZMacOSRestoreImage.latestSupported` up in a process of its own.
  [ADR-0090](0090-linux-machines-from-any-arm64-disk-image.md) unpacks every disk image the same way, in
  `osmatesd --unpack-image`.
- Date: 2026-10-20
- Evidence: `RestoreImagesTests` (the lookup's argument, the image it prints, what it says when it fails); probes on a
  macOS 27.0.1 (26A434) host: six lookups in one process over 18 minutes all worked; in another process every lookup
  after its installation service was ended with `kill -9` failed with VZErrorDomain 10001, and loading an IPSW after
  it worked; `osmatesd --latest-restore-image` and `osmates vm images` on this change; on this change one `osmatesd`
  answered four lookups over 21 minutes, the macOS suite's `vm create` among them.

## Context

The macOS suite of FX-30 creates its machine with `vm create --image macos`, which looks up
`VZMacOSRestoreImage.latestSupported` in `osmatesd`. On 2026-10-20 a second such create in one `osmatesd`'s life
failed at once, twice, with "The restore image catalog failed to load" (VZErrorDomain 10001, "Installation service
returned an unexpected error"). A restarted `osmatesd` created the machine.

Virtualization.framework looks the catalog up in `com.apple.Virtualization.Installation`, an XPC service it starts for
the calling process, and keeps its connection. In the failing `osmatesd` launchd ended that service with SIGKILL
("service inactive", termination 1, 9, 9) 10 minutes after the first lookup, while the host was swapping. The
connection reported an interruption, and the next lookup, once `MachineLibrary`'s 10 minutes for the newest image had
passed, could not check in with the service ("(ipc/send) invalid destination port"). A probe reproduced it: after its
service was killed, every lookup in the process failed, also lookups 2 seconds apart, while
`VZMacOSRestoreImage.image(from:)` still loaded an IPSW. In a process whose service stayed, lookups 3 seconds to
11 minutes apart all worked. Apple documents neither the service nor a way to reconnect.

## Decision

1. **A process for each lookup.** `RestoreImages.latest()` runs `osmatesd --latest-restore-image` and waits for it.
   The process looks the image up, prints it as JSON on standard output and exits 0, or says what failed on standard
   error and exits 1. Its installation service ends with it, so no lookup depends on a service ended before it.
2. **Errors.** What the process says is the error's text, so `vm create` and the creator show the framework's message
   as before. A process that says nothing gives its exit status. Cancelling the lookup ends the process.
3. **IPSWs stay in `osmatesd`.** `image(from:)` of a handed IPSW still works after the service has ended.
4. **Not used.** Retrying in `osmatesd`: every later lookup fails. The worker app: a lookup needs no window or
   machine, and the creator asks for the newest image before any creation exists.

## Consequences

- `vm create --image macos` and the creator's newest macOS work for the whole life of `osmatesd`.
- Each lookup starts a process, a fraction of a second beside Apple's catalog; the newest image is still kept for
  10 minutes.
- No canary: it would need a process with the entitlement that ends its own service; the probe's steps are above.
