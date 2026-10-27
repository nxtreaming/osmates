# ADR-0062: Reads of a share that viofs fails are read again until virtio-win ships its fix

- Status: accepted. Amends the read failure in the consequences of [ADR-0043](0043-shared-folders.md), adds to point 4
  of [ADR-0032](0032-agent-protocol-2.md) (the agent's reads) and to point 1 of
  [ADR-0055](0055-windows-suite-on-a-base-install.md) (`shares-reads`). Roadmap FX-25. The vCPU threads run at
  user-initiated QoS since [ADR-0070](0070-engine-threads-run-at-user-initiated-qos.md). Point 3 is amended by
  [ADR-0092](0092-user-docs-live-in-this-repository-and-osmates-com-publishes-each-releases.md):
  the known issue is in `docs/guide/known-issues.md`, not the README.
- Date: 2026-10-19
- Evidence: the agent's tests (`cargo test`: `reads_again_after_a_failed_page_in`, `stops_after_three_reads`,
  `does_not_read_again_after_another_error`, `reads_on_from_its_own_offset`),
  `WindowsSuitePlanTests.listsTheSuitesSteps`, `IntegrationTests.Windows` (`shares`, `shares-reads`). The source of
  `viofs` and `virtiofs.exe` at `mm322`, the tag of virtio-win 0.1.302, and at master `d92b9c07`; of KMDF at
  microsoft/Windows-Driver-Frameworks `b6191d95`; of WinFsp at `v2.1`. Microsoft's pages on
  `WdfRequestProbeAndLockUserBufferForWrite`, `EvtIoInCallerContext`, `EvtIoDeviceControl`, buffer access in WDF
  drivers, `MmProbeAndLockPages` and KMDF Verifier. Every run below was on clones of `winbase-409f8a5` (Windows 11 build
  26300.9457, `viofs` 100.103.104.30200, WinFsp 2.1) on 2026-10-19, with their vCPU threads at the default QoS and
  another virtual machine on the Mac using about 1.3 to 3.3 cores. Beside 12 `nice -n 20` spinners at a host load of 13
  to 26, with `virtiofs.exe`'s debug log off, two `Get-FileHash` of one 1 GiB file of a share at once failed with the
  in-page error in 10 of 10 rounds, both readers each time; one reader in 1 MiB reads passed 10 of 10 at a load of
  30 to 53. With the log on, each of 4 failures was a READ that `virtiofs.exe` sent and got no reply to, then WinFsp's
  Read returning `c0000006`. With KMDF Verifier on for `VirtioFsDrv` and a full boot, 17 of 20 readers in 10 rounds
  failed with "Incorrect function", each a READ with no reply and a Read returning `c0000002`; no Read returned
  `c0000006`, and the other 3 read the file whole; a second run at a higher load failed 20 of 20. With the agent before
  this change, 10 of 10 `vm copy` of the file beside a reader failed with `os error 999`; with this one 10 of 10 had its
  SHA-256 at a load of 97 to 195, and so did `vm clipboard read --files` of it. No read in any run returned other bytes.
  `shares-reads` passed twice on one kept clone: beside the spinners in rounds of 199, 278 and 74 s, 5 of 6 readers
  failing with the in-page error; without them in rounds of 36, 71 and 11 s, 3 of 6 failing; every copy had the hash.
  Upstream:
  [issue 1659](https://github.com/virtio-win/kvm-guest-drivers-windows/issues/1659),
  [PR 1633](https://github.com/virtio-win/kvm-guest-drivers-windows/pull/1633) and
  [PR 1669](https://github.com/virtio-win/kvm-guest-drivers-windows/pull/1669).

## Context

[ADR-0043](0043-shared-folders.md) found that a read of a share can fail in Windows with "Error performing inpage
operation", and why. What the sources say, at `mm322` and still at master:

- `virtiofs.exe` opens the device without `FILE_FLAG_OVERLAPPED`, so the I/O manager runs one request of its handle at a
  time, and runs WinFsp's dispatcher on 4 to 16 threads. WinFsp hands it each read with a buffer of WinFsp's own:
  release builds of WinFsp always double-buffer reads. In its debug log each of `Get-FileHash`'s 4 KiB reads came as a
  Read of 4096 bytes into one of two addresses.
- `Read` sends each piece of up to `max_pages` pages, 1 MiB from OSMates, as `IOCTL_VIRTFS_FUSE_REQUEST_READ`, a
  `METHOD_OUT_DIRECT` request whose output buffer holds a reply header and the address of WinFsp's buffer. Nothing
  selects another way to read.
- `viofs` takes device controls on one sequential queue at the default execution level, and registers no
  `EvtIoInCallerContext`. For a read, `HandleFuseRead` locks that address with
  `WdfRequestProbeAndLockUserBufferForWrite` in `EvtIoDeviceControl`, before it queues anything to the device. Requests
  complete in its interrupt DPC.
- Microsoft's pages: that call needs `PASSIVE_LEVEL` and the process that sent the request; `EvtIoDeviceControl` may run
  at `DISPATCH_LEVEL`; a user address that a request carries in its buffer is to be locked in `EvtIoInCallerContext`,
  which runs in the sender's thread before the request is queued. Microsoft words the rule for buffered requests; that
  it holds for an address in a `METHOD_OUT_DIRECT` output buffer is inferred, as the address names the sender's memory
  either way.
- KMDF completes the IRP, then lowers the queue's count of requests the driver holds, then hands the next request to the
  driver in the same thread. The next request on the handle can be sent once the completion ends the last caller's
  wait, so it can arrive in between; it waits in the queue and reaches `viofs` from the DPC, at `DISPATCH_LEVEL`, in
  whatever process the DPC interrupted. Only KMDF Verifier checks the IRQL there, and refuses the call with
  `STATUS_INVALID_DEVICE_REQUEST`, which reaches WinFsp as `STATUS_NOT_IMPLEMENTED`. Without it `MmProbeAndLockPages`
  runs: the fault raises `0xD0000006`, the request fails with `ERROR_SWAPERROR` before `viofs` queues anything to the
  device, and `virtiofs.exe` fails the read with `STATUS_IN_PAGE_ERROR`.
- Where the interrupted process has a resident, writable page at that address, the lock takes that page instead: the
  device would write the file's bytes into that process, and WinFsp would copy its own buffer to the reader with no
  error. For a read of up to 64 KiB that buffer is a reused one holding an earlier read's bytes, perhaps another file's;
  for a larger read it is zeros. Nothing here has shown it.
- The gap is the rest of one DPC after the IRP completes. A Mac that keeps the vCPU running it waiting widens it; with
  several readers a request waits at every completion.
- `virtiofs.exe` gives `STATUS_IO_DEVICE_ERROR`, Win32 1117, for a device reply it refuses and for the file server's
  EIO; a FUSE error it does not know becomes `STATUS_UNSUCCESSFUL`, Win32 31. Upstream's issue names 1117 in its title;
  every failure measured here and reported there is 999.

The host cannot see the failed reads: the device and the file server log nothing per request, and the request never
reaches them. `virtiofs.exe`'s debug log shows each READ it sends and each reply it gets.

The fast read came in March 2026 (`2e841ca8`), first tagged `mm318`. Upstream tracks the failure in issue 1659, opened
2026-09-29 with QEMU and virtiofsd on x64; a comment there reports it on Windows 11 on Arm with another virtio-fs
device. PRs 1633 and 1669 both lock the buffer in `EvtIoInCallerContext` and keep the sequential queue. On 2026-10-18
both were open, 1633 approved by two reviewers and 1669 waiting for review, and no release carried either; the
newest tag, `mm324`, is from September. Upstream does not test Arm64 drivers
([spike S8](../spikes/2026-10-09-s8-virtio-win-arm64.md)).

What OSMates controls, and what it does to the gap:

- The depth of the device's queues, 256 and 1024: the sequential queue and the synchronous handle keep one request at
  the device, so no depth binds.
- The size of a READ, `max_pages`: `virtiofs.exe` splits reads at it, and a copy reads 1 MiB at most, so a larger value
  changes nothing and a smaller one adds READs.
- When the device notifies: the gap opens in the guest after the DPC has taken the answer, so a later or batched
  notification only moves it.
- How the Mac schedules the vCPUs: their threads run at the default QoS. WE-17 plans user-initiated QoS, which would
  narrow the gap under load and close nothing. Where the interrupt goes is the guest's to choose.

Other ways that leave `viofs` alone:

- An older release. No tag has the fix of `0b1a0ab4` for a stack overflow in `virtiofs.exe` on a long name without the
  fast read: both first ship in `mm318`. 0.1.285, the first with an Arm64 `viofs`, also lacks `mm317`'s checks of device
  answers.
- A `virtiofs.exe` of OSMates' own that sends a READ only when nothing else is in the driver. The next request on the
  handle can still arrive before KMDF lowers its count, so it narrows the gap without closing it, and OSMates would ship
  a changed build of another project's program.
- `viofs`' interrupt and `virtiofs.exe`'s threads pinned to one vCPU. It rests on the DPC running on the interrupt's
  processor and on the handle's serialization, which Microsoft does not state as guarantees for this, puts the service
  on one vCPU, and must be applied again whenever the service restarts.
- `vm copy` and the MCP file tools reading the Mac's file for a path on the shares' drive, as the window's clipboard and
  drags hand such a file over. `osmatesd` runs the copy, so macOS would ask again for a share in Documents, Desktop or
  Downloads; it would open a path the guest names, which must not follow a link left in the share; and it would change
  for good what those tools read, to avoid a bug that goes with virtio-win's fix. Folder copies through the agent's
  archive instead of Windows' tar fall on the last point too.

`viofs` is pinned by its digests in `ThirdParty/virtio-win`, and the suite turns automatic updates off: a machine's
`viofs` changes only when OSMates takes a release.

## Decision

1. **Owner.** The failure is `viofs`'. OSMates keeps virtio-win 0.1.302 unchanged, and neither patches, rebuilds nor
   signs `viofs` or `virtiofs.exe`. The device and the file server stay as [ADR-0043](0043-shared-folders.md) has them.
2. **The agent reads again.** A read that Windows fails with `ERROR_SWAPERROR` (999) is read again at the same offset,
   three reads in all; then the error is returned as before. Reads keep their own offsets, not the file's position. It
   covers `file/read`, `file/digest` and the files `archive` packs: `vm copy` of a file, the MCP file tools,
   `vm clipboard read --files`, and the share files the window's clipboard and drags copy rather than give by path. A
   folder copy runs Windows' tar and is not covered. It applies to any file: a disk that fails a page-in fails three
   times. Only 999: 1117 is another failure. This adds to point 4 of [ADR-0032](0032-agent-protocol-2.md); the
   protocol does not change, and machines get it through the agent's own update
   ([ADR-0040](0040-guest-agent-updates-itself.md)).
3. **Known issue.** README, [ADR-0043](0043-shared-folders.md)'s consequences and RL-12's list say: a program's read of
   a share in Windows can fail with "Error performing inpage operation", more often with several reads at once and while
   the Mac is busy; the Mac's file is not affected; reading again works; `vm copy` of a file and
   `vm clipboard read --files` read again by themselves, a folder copy can still fail; from the code alone a read could
   rarely return wrong bytes without an error, which no test has shown; virtio-win tracks it in issue 1659.
4. **Suite.** `shares` keeps its 1 MiB reads and its retry, now recording the known issue `FX-25: viofs locks a read's
   buffer outside the reader's context (virtio-win #1659)`. A new step after it, `shares-reads`, shares a folder with a
   1 GiB file of random bytes and in 3 rounds runs at once two `Get-FileHash` of it, in 4 KiB reads, and a `vm copy` of
   it. A reader ends with the file's SHA-256 or the in-page error; anything else fails the step, a wrong hash first. The
   copy must have the hash. The in-page errors are recorded as the known issue, intermittent: the step passes whether
   they show or not, since nothing but an OSMates change brings the fix to a machine.
5. **WG-02.** The failure does not hold WG-02 open while no wrong bytes have been seen in `shares`, `shares-reads` and
   the agent's runs, the only failure is the in-page error and reading again works, OSMates' own copies of a share's
   file succeed, and the known issue of point 3 is published.
6. **Upstream.** No new issue. A comment for issue 1659 adds only what is new there, KMDF Verifier's result and the
   Windows build, and asks for a release with an Arm64 `viofs` signed as 0.1.302's is. It is a draft: it goes upstream
   only if the project's owner posts it.

   > One more data point for the cause in #1633 and #1669, on Windows 11 Arm64 build 26300.9457, viofs
   > 100.103.104.30200 (0.1.302), WinFsp 2.1.
   >
   > With KMDF Verifier on for VirtioFsDrv (`Parameters\Wdf`, `VerifierOn` 1, `DbgBreakOnError` 0), the reads that
   > failed with 999 now fail with ERROR_INVALID_FUNCTION, and WinFsp logs Read returning c0000002: 17 and then 20 of 20
   > readers in two runs of 10 rounds of two concurrent `Get-FileHash` of a 1 GiB file, each after a READ that
   > virtiofs.exe sent and got no reply to, and no Read returning c0000006. Without the verifier, and with the debug log
   > off, 10 such rounds failed 20 of 20 readers with STATUS_IN_PAGE_ERROR. On this path only the verifier's IRQL check
   > in `WdfRequestProbeAndLockUserBufferForWrite` returns STATUS_INVALID_DEVICE_REQUEST before the request is queued,
   > so `HandleFuseRead` runs above PASSIVE_LEVEL there.
   >
   > We run with Secure Boot on and can only use signed drivers. Could the fix go out in a release with the Arm64 viofs
   > attestation-signed, as 0.1.302's is?

7. **Taking the fix.** When a release carries PR 1633 or 1669 with an attestation-signed Arm64 `viofs`, OSMates takes
   it as `ThirdParty/virtio-win` says, every driver together, and runs `shares-reads`' two readers for 10 rounds beside
   12 spinners at a host load of 13 to 26, as in Evidence, with no in-page error. Every round failed here, so the share
   of failing rounds is at least 0.74 with 95% confidence, and at that share 4 clean rounds already leave less than a 1%
   chance that the error is still there. Then the read again of point 2, `shares`' retry, the known issue and
   `shares-reads`' known-issue line go. Machines get the driver through WG-09's driver updates, or are created again.

## Consequences

- Until then a program reading a share in Windows can still fail at random, Explorer's copies and builds among them;
  reading or copying again works.
- `vm copy` of a file and `vm clipboard read --files` from a share do not fail from it; three failures in a row on one
  read are reported as before. `vm copy` of a folder can fail, and copying again works.
- Wrong data without an error cannot be ruled out from the code until the fix. `vm copy` would report it, since it
  checks the copy's SHA-256 against the guest's; an MCP file read or a program in the guest would not notice. The suite
  hashes every read, and no run has shown it. From the code alone the same rare case could also overwrite a page of
  another program in the guest, which no run has shown either.
- `shares-reads` adds about 2 minutes to the suite, and up to 10 on a busy Mac. It keeps 3 rounds though a round took
  up to 278 s beside the spinners; without them rounds took 11 to 71 s.
- A disk that really fails a page-in is reported two reads later, milliseconds; the read again never turns an error into
  success but by a read that succeeded.
- Machines keep the `viofs` they were installed with; the fixed one reaches them through WG-09's driver updates, or by
  creating them again. The agent's read again reaches them through its own update.
