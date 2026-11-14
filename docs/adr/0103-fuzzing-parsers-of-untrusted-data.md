---
status: accepted
date: 2026-10-28
---

# ADR-0103: A threat model names each trust boundary, and every parser of untrusted bytes has a fuzz target

## Context

The guest is untrusted ([ADR-0016](0016-guest-agent.md), [ADR-0043](0043-shared-folders.md)), but nothing listed where
untrusted bytes enter, which code reads them, in which process, and what a fault there costs. The image unpacker had
seeded mutations ([ADR-0090](0090-linux-machines-from-arm-disk-images.md)), the FUSE server unseeded random
requests, and the engine's devices nothing.

Where a fault lands:

- A machine on the engine runs its device models in its worker. Register files run on the vCPU thread that trapped,
  xHCI transfers and the USB devices on the vCPU thread that rang the doorbell, virtio-net, gpu and fs on queues of
  their own, NVMe's admin queue on a queue and its I/O on a pool, TPM commands in libtpms on the TPM's queue. An MCP
  client's clipboard PNG is decoded by ImageIO there too. The worker has the hypervisor and virtualization
  entitlements and no App Sandbox ([ADR-0091](0091-quitting-a-machine-asks-first.md)). A trap ends the worker and
  stops its machine as a pulled plug would, and `osmatesd` marks it failed. A memory fault would run code as the
  person.
- The guest agent's replies are parsed in the worker, on both engines.
- `osmatesd` reads signatures and checksum lists of downloads, the agent's workspace stream, the GPT of a macOS
  machine's disk it grows ([ADR-0088](0088-growing-machine-disks-and-guest-volumes.md)) and the
  guest's SSH host keys. A trap there fails the requests and jobs in flight ([ADR-0031](0031-long-operations-run-as-jobs.md) point 9);
  machines go on, and their workers rejoin ([ADR-0010](0010-workers-rejoin-a-restarted-daemon.md)).
- Images unpack and get their boot check in `osmatesd --unpack-image`, a child without a sandbox whose fault fails one
  creation.
- `osmates mcp` reads the MCP client's messages and user-data in the agent's own process.
- The guest agent, root or LocalSystem in the guest, reads the host's frames, its session helper's frames, a
  workspace's gitignore files and the clipboard's bitmaps.

Tools on this platform:

- Xcode's toolchain has no libFuzzer runtime, but its `swiftc` emits libFuzzer's coverage instrumentation, and its
  AddressSanitizer works with `swift test --sanitize address`. libFuzzer is portable C++ that also runs as a library.
- Swift Testing's exit tests run a closure in a child process and report how it ended, so one trap fails one test.
- cargo-fuzz runs libFuzzer for Rust, with AddressSanitizer, on a nightly compiler.

## Decision

1. **Threat model.** [`docs/threat-model.md`](../threat-model.md) names the assets, the security side of each process,
   and each trust boundary: the guest to the worker's device models; the guest agent to the host, over vsock or the
   USB serial port; the guest's files and disks on the Mac; the network to the worker; downloaded images and
   signatures; images and discs the person hands over; MCP clients to `osmatesd`; other local users and processes;
   inside the guest; guest text to people and models, which ADR-0102 owns. For each it says what crosses,
   which code reads it, the process and thread, what a crash costs, what code execution would give, the controls and
   their ADRs, and what is left.
2. **Parsers.** Its table has a row for every parser of untrusted bytes with its fuzz target, or `none:` and why:
   Apple's code, a peer that is OSMates' own program, bytes authenticated before they are read, bytes passed on
   unread, a fixed decode that needs a vCPU, or a format only OSMates or a library it links writes. `Not yet fuzzed`
   names parsers whose targets are not yet merged. `ThreatModelTests` checks the
   headings, that every target has a corpus folder with a file, and that every corpus folder has a row. A change that
   adds a parser adds its row and its target.
3. **Swift harness.** In `OSMatesTesting`:
   - A target is a function of a byte buffer with the shape of libFuzzer's entry point, a size cap, seeds, boundary
     words and tokens.
   - A structured target reads its input as operations: a byte picks one, the next bytes are its arguments, and an
     input that runs out reads zeros and ends the program. Targets over a fixture take patches of named regions.
     Seeds are programs written with the same encoding, the way the unit tests drive the code.
   - Its own mutations come from SplitMix64 with a seed: bit flips; bytes and 2, 4 and 8-byte words set to boundary
     values (0, 1, all ones, the type's limits, page and ring sizes, the target's words such as the end of its guest
     RAM and addresses near 2^64); the target's tokens; inserts, erases, copies within the input, and splices with
     another corpus input.
   - Each module's `FuzzTests` runs every target in an exit test, at most four children at once. The child keeps its
     standard error in a file, runs the target on a thread of its own, and writes each input to a file before running
     it in an autorelease pool of its own; a watchdog aborts an input past its limit, in the child and in a replay. A
     failed check is a `fatalError` naming the property. When the child fails, the parent records the input and the
     end of the standard error as attachments, the input as base64 in the issue when it is at most 4 KiB, a copy under
     `.build/fuzz/findings/<target>/` in `make fuzz`, and `OSMATES_FUZZ_REPLAY=<target>:<file>`, which runs it again in
     the test process. `make test` sets `SWIFT_BACKTRACE=enable=yes`, so a child that traps prints its file and line.
   - Each input builds its devices and ends at the barrier they already have for snapshots and stop, so a fault on a
     device's own thread falls inside its input; the DVD drive's reads end before the next operation.
4. **Coverage.** `make fuzz` builds libFuzzer from the copy of LLVM's sources in libfuzzer-sys 0.4.13, the version the fuzz crate pins, with Xcode's clang (`scripts/build/fetch-libfuzzer.sh`), and links it into an AddressSanitizer build
   whose Swift is compiled with `-sanitize-coverage=edge,inline-8bit-counters,pc-table,trace-cmp`. The exit test's child
   hands the target to `LLVMFuzzerRunDriver`. libFuzzer's own timer acts only on the thread that started it, which
   SIGALRM never reaches in the child, so libFuzzer gets `-timeout=0` and the harness's watchdog is the limit for one
   input under both engines. `ASAN_OPTIONS` holds `strip_env=0`, so the child keeps the runtime its parent was started
   with, and `handle_sigtrap=1`, so a Swift trap is reported with its stack. `make test` uses the harness's own mutation
   without coverage, so it needs no download.
5. **Budgets.** `make test` runs the unit tests first, then, in a second `swift test` on the same build, replays every
   corpus and runs a fixed number of mutations per Swift target from a seed of its name: 400, and 10,000,
   5,000 and 5,000 for `qcow2`, `tar` and `xz`, as `UnpackerFuzzTests` ran. Its time limits are watchdogs: 5 seconds
   an input. `cargo test` replays the agent's corpus on the pinned stable, each input under 10 seconds. `make fuzz`
   runs each target `FUZZ_SECONDS`, 60 by default, at most 10 seconds an input, with a seed it prints or
   `OSMATES_FUZZ_SEED`; `FUZZ_TARGETS` picks targets, each of which needs its corpus folder, and `FUZZ_JOBS` how many
   run at once. An allocation over 512 MiB, twice the largest a device makes by design, is a finding.
6. **Corpus.** `Packages/OSMatesKit/Fuzz/<target>/` holds `seed-*` files, which `OSMATES_FUZZ_WRITE_SEEDS=1` writes
   from each target's seeds and writes again when an encoding changes, and `crash-<12 hex digits of SHA-256>` files of
   fixed findings, which are only added. Git treats them as binary.
7. **Targets.** By boundary:
   - Guest to the worker's device models: `virtqueue`, `xhci` (registers, command ring, device context base array,
     contexts, transfer rings, event ring segments, with the machine's USB devices), `usb-hid`, `usb-serial`,
     `usb-storage` (Bulk-Only and SCSI), `nvme-prp` (PRP lists, DSM ranges), `nvme-commands`; `virtio-pci`,
     `virtio-net` (frames from the network too), `virtio-gpu`, `virtio-fs`, `mmio` (PL011, PL031, flash, generic event
     device, power supply, the TPM's physical presence region, PCI host), `fw-cfg` (with ramfb's configuration and the
     generation counter's address), `tpm-fifo`, `tpm-commands` (libtpms as OSMates links it), `console-faults`.
   - Guest agent to the host: `agent-frames`, `agent-replies` (every reply and its bytes, through a scripted agent),
     `workspace-stream` (and the patch made from it), `ssh-host-key`.
   - The guest's files and disks on the Mac: `gpt`.
   - Downloaded images and signatures, and images handed over: `qcow2`, `tar`, `xz`, `openpgp`, `image-checksums`
     (checksum lists, and the digests the person or an MCP client gives); `efi-boot-check` came with
     ADR-0117 and takes the unpacker's FAT16 and FAT32 disks. Debian's `InRelease` and `Packages` are read
     only after their signature or digest, so they have none.
   - MCP clients: `mcp-messages`, `user-data`. Other local programs: `app-links` (`osmates://`, the update's link
     among them).
   - Recordings and diagnostics: `cast-writer` (a program's output into a cast), `recording-index` (the index as the
     app and the command line read it), `diagnostics-text` (a console's newest lines, image markers and redaction).
   - Inside the guest, in the agent: `agent_frame`, `agent_helper_wire`, `agent_gitignore`, `agent_dib`,
     `agent_host_request`.
8. **Guest agent.** The crate gets a library with `protocol`, `gitignore`, `helper_wire`,
   `clipboard_limits`, `clipboard_formats` and `host_request`, which the executable uses under their old paths;
   `fuzzing`, the targets' bodies and a memoized copy of the unpruned wildmatch that `agent_gitignore` checks the
   pruned one against, compiles only under `cfg(fuzzing)` or in tests. `osmates-agent/fuzz` is a cargo-fuzz crate, a
   workspace of its own on the nightly its `rust-toolchain.toml` pins, with libfuzzer-sys 0.4.13 and its corpus in
   `fuzz/corpus/<target>/`; nothing OSMates ships depends on it. `make lint` checks its `Cargo.lock` with
   `cargo metadata --locked` on the pinned stable. `make fuzz` installs cargo-fuzz 0.13.2 into `.build/cargo-fuzz`
   and runs each target with `-max_total_time`, `-timeout=10` and `-malloc_limit_mb=512`, the committed corpus read
   only, its build, new inputs and findings under `.build/fuzz/agent`; `make fuzz-agent` runs only the agent's targets
   and `make fuzz-swift` only the Swift ones. `make fuzz OSMATES_FUZZ_REPLAY=agent_<target>:<file>` runs that one input
   through `cargo fuzz run`.
9. **Findings.** A finding is fixed when it is found, with its input as a `crash-*` file and a unit test when
   the guest sees the change. The device answers as it already answers the nearest case, else as hardware or QEMU does:
   an address that wraps past 2^64 is outside guest RAM, so a transfer gets TRB Error, as one whose buffer is outside
   RAM does in either direction, an output context gets Parameter Error and an event ring segment is refused as one of a
   bad size is; a doorbell, a port's resume or wake, and a scheduled check each fetch at most 2^16 TRBs, Link TRBs among
   them, and Stop Endpoint's walk counts against its run of the command ring; a control transfer gives its device at
   most its wLength, as QEMU's do; the DVD drive stalls an IN transfer too short for its CSW; fw_cfg
   zero-fills past an item in guest memory, refuses a write that does not fit before reading guest memory and moves
   its offset only through the item, as QEMU does; a GPU resource's sides are bounded before their product, as a
   restore bounds them; and a restore takes every state the guest's writes can leave, such as features a driver wrote
   that FEATURES_OK refused and offloads it kept after it cleared FEATURES_OK, but for a receive buffer virtio-net holds
   whose descriptors the guest changed since, which the restore walks again and refuses, at the cost of that guest's
   own saved state. A finding that takes more than a day is tracked separately.

   The agent's wildmatch stops a star's retries on git's aborts, as wildmatch.c does; a digest is ASCII
   hex; an index line naming a file no recording makes is left out of the export and the trajectory; a console's
   newest lines start at a whole character; `osmates mcp` refuses a request whose id is still running, or cancelled and
   not yet ended, as MCP forbids reusing one; and the next `osmatesd` closes a recording left open through the cast and
   video names it gives and plain files only.
10. **CI.** Pull requests run `make test`, with its replays and fixed mutations, on the pinned stable Rust; no nightly
    and no libFuzzer download runs in them. Scheduled fuzzing on hosted runners waits for the public repository
    where they cost nothing. Changes to a parser in the table require `make fuzz FUZZ_SECONDS=60`.
11. **Copy once, check once.** Device code copies a guest structure once and checks the copy, as `NVMeCommand`, `TRB`
    and the virtqueue's descriptors do, and checks a guest address lies in RAM with its whole extent when it takes
    it; arithmetic on one not yet checked uses `addingReportingOverflow`. The targets run on one thread and cannot
    find a value the guest changes between two reads.
12. **ImageIO.** The worker decodes an MCP client's clipboard image with `kCGImageSourceAllowableTypes` set
    to PNG, so the client's bytes reach ImageIO's PNG reader alone.

## Consequences

- A trap in a parser fails one test with its input and its standard error, in CI too, not the whole run.
- `make test` takes longer, all of it after the unit tests: on 2026-10-28, with other builds on the Mac, its Swift tests
  took 199 seconds where main's took 140 on the same build, the second run 53 of them, `UnpackerFuzzTests` among them.
  The 14 additional device and protocol targets add little: on 2026-10-29 the second run took 37 seconds, and 39 with the original device targets alone on
  the same build, as their children run four at a time beside `UnpackerFuzzTests`, which take the longest. While a
  guest loaded the Mac, `UnpackerFuzzTests` once passed their 3-minute limits there.
- `make fuzz` downloads libfuzzer-sys' crate and builds libFuzzer on first use, builds the package again with
  AddressSanitizer and coverage, and installs the pinned nightly through rustup and cargo-fuzz into
  `.build`.
- AddressSanitizer covers OSMates' Swift and the agent's Rust, not libtpms and libcrypto, which come prebuilt;
  libtpms is fuzzed upstream in OSS-Fuzz.
- The worker without App Sandbox stays the main residual risk, which the threat model says, with files from a guest
  that carry no quarantine and the root agent on paths unprivileged guest users can write.
- The agent's executable reaches its parsers through the library, and its behaviour changes only where the
  amendment of ADR-0082 point 8 says.
- The image, signature, MCP, recording, diagnostics and guest agent targets add 3 to 7 seconds to `make test`'s second run: on 2026-11-02, on one build
  at a load of 6 to 11, it took 34, 38 and 35 seconds with every Swift target, and 31, 30 and 31 with main's targets
  and the unpacker's three, so `openpgp`, `mcp-messages` and `efi-boot-check` keep 400 mutations. Alone, past the 5
  seconds a run takes to start, `mcp-messages` took 7 seconds, `qcow2` 6 and the others about 1.

## Alternatives

- libFuzzer through a swift.org toolchain: a second Swift toolchain to keep in step with Xcode's SDK, here and in CI.
- LLVM's release source for libFuzzer: LLVM ships one 179 MB tarball, where the crate carries the same folder under a
  crates.io checksum.
- A coverage-guided engine of OSMates' own over `-sanitize-coverage`: a fuzzer to write and keep.
- Randomized Swift Testing arguments without a corpus: nothing to replay or keep.
- A process per input: far slower, and one child per target with the input on disk tells as much.
- A command the guest left without a completion as a finding: a guest may do that rightly; a call that never returns
  is the finding, through the watchdog.
- cargo-fuzz in pull request CI: a nightly in every run, where the stable replay keeps the regressions.
- cargo-bolero or afl.rs: another framework, or AFL++ to install; cargo-fuzz is the documented way.
- Fuzzing Apple's parsers: Virtualization.framework's devices, ImageIO, `bsdtar`, Compression, `diskutil`, `hdiutil`
  and `ssh`. The threat model says where each runs.
- Fuzzing `osmatesd`'s decoding of requests: only OSMates' signed programs connect, and the values an agent chose
  reach validation through `mcp-messages`.
- App Sandbox for the worker, and quarantine on files from a guest, here: changes of their own.

## Amendments

- [ADR-0006](0006-project-structure-and-tooling.md), layout and automation: `make fuzz` and
  `scripts/build/fetch-libfuzzer.sh`; the corpus in `Packages/OSMatesKit/Fuzz`; `make test` runs the fuzz suites in
  a second `swift test` after the unit tests. Adds a library beside the guest agent's executable and
  `osmates-agent/fuzz`, a cargo-fuzz crate on a nightly of its own that builds nothing OSMates ships.

- Amends the evidence of [ADR-0090](0090-linux-machines-from-arm-disk-images.md): `UnpackerFuzzTests`
  become the `qcow2`, `tar` and `xz` targets, with the same mutation counts and committed seeds.

- Amends point 8 of [ADR-0082](0082-workspaces-and-shares-on-virtualization.md): the agent reads a folder's
  `.gitignore` and `.git/info/exclude` without a link at the last name, only as a plain file, through plain
  folders for `info/exclude`, and not past 100 MiB, and its wildmatch prunes as git's does; points 10 and 16
  of [ADR-0101](0101-recording-and-exporting-agent-sessions.md): an index line naming a file no
  recording makes is left out (point 16), and the next `osmatesd` ends a cast or a video only under the name
  it gives it (point 10); and [ADR-0012](0012-mcp-server.md): a request whose id is still running, or
  cancelled and not yet ended, is refused.

- Point 7 is amended by [ADR-0099](0099-engine-uses-usb-audio.md): `xhci`
  takes Isoch TRBs, with OSMates Audio on port 9 and the isochronous scheduler's wakes on its clock, and
  `usb-audio` fuzzes that device and the machine's sound behind it.

- Points 3 and 7 are amended by [ADR-0102](0102-guest-content-is-marked-and-bounded.md):
  `guest-data`, in `MCPFuzzTests`, fuzzes the marks and bounds on guest text in MCP results, for guest text to
  people and models, and `FuzzCorpus.suites` names each module's targets, so a corpus folder no suite runs
  still fails.

- `tpm-crb` comes with [ADR-0105](0105-tpm-interfaces-for-windows-and-linux.md); point 7 keeps
  `tpm-fifo`.

- Point 7 is amended by
  [ADR-0107](0107-agent-window-and-machine-access-settings.md):
  `cast-text`, in `DomainFuzzTests`, fuzzes a recording's casts on their way to the app.

- Point 7 is amended by
  [ADR-0113](0113-precise-scrolling-and-relative-pointer-capture.md):
  `usb-hid` picks the keyboard, the tablet or the mouse and has seeds for feature reports, and `xhci`'s
  machine has the mouse on port 10.

- Point 7 is amended by
  [ADR-0115](0115-windows-installation-media-and-regional-settings.md):
  the targets `udf` and `wim-image-list` read the ISOs handed over.

- Point 7 is amended by [ADR-0117](0117-imported-windows-machines-keep-system-uuid.md): targets
  `vmdk`, `expanding-disk` and `machine-bundle` in `ImagesFuzzTests`, and `efi-boot-check` in
  `DomainFuzzTests`.

- [ADR-0129](0129-quarantining-files-transferred-from-guests.md) quarantines files from a
  guest, which the consequences and alternatives below leave to a separate decision.

- Point 7 is amended by
  [ADR-0131](0131-guest-initiated-snapshots-reverts-and-restarts.md): the
  agent's target `agent_host_request`; `cargo test` replays its corpus, and `agent-replies` gains `host/next`
  replies. The corpus is in `osmates-agent/fuzz/corpus/agent_host_request`.

- Point 7 is amended by
  [ADR-0141](0141-license-files-and-payment-messages-removed.md):
  There is no `license-file` target, as no license file is read.

- Point 8 is amended by
  [ADR-0145](0145-windows-login-waits-for-password-focus.md): the
  library gains `logon_wire`, the request and answer of the Windows login screen's helper, and
  `agent_helper_wire` reads every frame through them, also past a frame that ends a resident helper's calls.

- Points 2, 7 and 8 are amended by
  [ADR-0146](0146-linux-accessibility-through-user-session-helper.md):
  a parser that runs as the account whose programs write its bytes, and whose results reach a more privileged
  process only across a boundary with its own target, may have no target of its own, as zbus's reading of
  D-Bus headers in the Linux session helper; the agent's target `agent_atspi_replies` reads AT-SPI's replies
  through the walk; the library gains `tree`, the walk and AT-SPI's rules, and the `fuzz` feature, which the
  fuzz crate turns on for zvariant; and `agent-replies` gains trees without a display.

- [ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md): Point 9 is amended on 2026-11-03:
  every hex field from outside is ASCII hex, not only a digest, since `Character.isHexDigit` also takes the
  fullwidth digits and letters: the ids of jobs, questions, recordings, tunnels, guest programs and guest
  calls, the clipboard's, a file's and the workspace stream's digests, a layout's HKL, a stop code, a test's
  USB IDs, and the digits of an escape a cut keeps whole. Each parser keeps its case rule. `guest-data`'s
  oracle takes the same rule and gains the seed `fullwidth-escapes`.

- [ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md): Point 9 is amended on 2026-11-03: a
  number in text from outside is ASCII digits without a sign, checked through `isASCIIHex` or
  `isASCIIDigits(radix:)` before `init?(_:radix:)`, which takes a leading `+` or `-`, and `-0` as zero for an
  unsigned type: a MAC address, an IPv4 address and a subnet's prefix, a port forward's key, the macOS version
  the agent names, the seq of an audit file's name and of a logged head, an input language's LCID, the escapes
  of a client's YAML and TOML, a VMX file's UUID, `|XX` escapes, CPUs, memory and devices, a VMDK descriptor's
  CIDs and extents, a DiskDescriptor.xml's numbers, a tar's number fields, an ar member's size, a 416's
  `Content-Range`, `vm_write_file`'s mode, the size of `osmates agent resize`, the time in a report outbox's
  file name and the reports endpoint's `Retry-After`. A YAML number keeps its one sign. `agent-replies`,
  `vmdk`, `expanding-disk`, `machine-bundle` and `tar` gain a seed with a sign.

- Point 7 is amended by
  [ADR-0086](0086-worker-enforces-network-egress-policy.md) on
  2026-11-03: `egress-frames`, `egress-dns`, `egress-tls-hello` and `egress-http-requests`, in
  `EgressFuzzTests`, read what the worker's egress filter reads from the guest and the network.

- Point 7 is amended by
  [ADR-0147](0147-importing-machines-and-exporting-disks.md)
  on 2026-11-03: `machine-bundle` takes an Apple backend's config.plist, the VM.bundle layout, other disks,
  saved states and layers beside a disk, with Virtualization.framework's initializers stubbed out, and
  `efi-boot-check` runs the import's whole detection order, a macOS disk among its seeds.

- Amended by [ADR-0150](0150-local-mcp-over-authenticated-http.md) on
  2026-11-04: the fuzz target `mcp-http`, requests to `osmates-remoted`'s MCP endpoint through the screen, the
  bearer and the checks of a POST, a GET and a DELETE. A request's Content-Length and an Accept quality take
  no sign, as point 9 says.

- Amended by
  [ADR-0151](0151-mac-pairing-and-remote-machine-control.md) on
  2026-11-04: the fuzz targets `pairing-message` and `device-message` for the device protocol's frames.

- Amended by [ADR-0160](0160-proxy-credentials.md) on 2026-11-09: the fuzz targets `egress-credential-hello`, the
  worker's buffered ClientHello on a flow to a granted host and the route it names, `credential-http-messages`,
  `osmatesd`'s HTTP/1.1 heads and chunked bodies from the guest and the service, and `credential-websocket-frames`, a
  service's WebSocket frames as the proxy scans them.
- [ADR-0133](0133-macos-snapshots-before-os-updates.md) (2026-11-10) adds `softwareupdate-listing` to the parser
  table and `DomainFuzzTests`: a macOS guest's `softwareupdate --list`, its labels, titles and versions.

- Point 7 is amended by [ADR-0167](0167-secure-boot-for-signed-linux-loaders.md) on 2026-11-10: `authenticode`, in
  `ImagesFuzzTests`, fuzzes a loader's PE headers, certificate table, WIN_CERTIFICATE entries and PKCS#7 signed data
  against a test CA and Microsoft's UEFI CAs; `efi-boot-check` also reads the loader's file, at most 64 MiB.

- Point 7 is amended by [ADR-0172](0172-firmware-updates-between-bitlocker-suspend-and-resume.md) on 2026-11-10:
  `variable-store-layout`, in `DomainFuzzTests`, reads a Windows machine's `nvram.bin` headers before a firmware
  update, and `agent-replies` gains `bitlocker/status`, `bitlocker/suspend` and `bitlocker/resume`.
- Point 7 is amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-10: `capture-frames`, in
  `GuestAgentFuzzTests`, reads a guest's capture connection after two credits and a full request, and
  `view-message`, in `DomainFuzzTests`, reads a view's messages both ways.
- Point 7 is amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-11: `webauthn`, in `DomainFuzzTests`, checks a
  browser's passkey registration and sign-in at the tailnet name, and `tailnet-http`, in `RemoteFuzzTests`, reads a
  tailnet peer's request to that browser's endpoint, its Host, Origin, cookie, path and JSON body, with and without a
  live session.
- Point 7 is amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-11: `device-message` also reads `/v1/view`'s opening frame, a view's refusal
  with its reason, a paired Mac's `signIn` and its `signedIn` answer, and its `control` and the `controlled` answer.
- Point 7 is amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-11: `tailnet-http` also reads a view's
  upgrade at the tailnet name, which only this origin, a live session and one machine pass.
- Point 7 is amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-11: `device-message` also reads a
  paired Mac's `control` with `end`, `sessionUndo`, `undoAgentSession` and `power`, and the `sessionUndo`, `undone`
  and `powered` answers.
- Point 7 is amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-12: `tailnet-http` also reads a
  signed-in page's control bodies, which reach osmatesd only from their routes, as the session's passkey, naming a
  machine within the device protocol's bounds.
- Point 7 is amended by [ADR-0082](0082-workspaces-and-shares-on-virtualization.md) on 2026-11-11: `powershell-stderr`,
  in `DomainFuzzTests`, reads Windows PowerShell's standard error from a guest's command: the CLIXML line, its blocks
  through XMLParser, their strings and `_xHHHH_` escapes.
- Points 7 and 8 are amended by [ADR-0175](0175-accelerated-linux-input-through-the-agent.md) on 2026-11-11:
  `input-lights` reads the keyboard's lights from the agent's input connection in the worker, and `agent_input` the
  worker's input events in the agent. The library gains `input_wire`, the input connection's events, routing and
  releases.
- Points 7 and 8 are amended by [ADR-0015](0015-linux-machines-from-cloud-images.md) on 2026-11-11: `dns-queries`
  reads the agent's frames on the DNS connection in the worker, and `agent_dns` a program's DNS query and the worker's
  frames in the agent. The library gains `dns_wire`, the DNS connection's frames, the checks of queries and answers,
  and resolved's drop-in.
- Point 7 is amended by [ADR-0186](0186-templates-through-oci-registries.md) on 2026-11-12: `machine-image`, in
  `DomainFuzzTests`, reads a registry's manifest and a template image's config through `MachineImageLayout`, and
  checks that every chunk it keeps is a range of one of its files.
- Point 7 is amended by [ADR-0187](0187-linux-on-the-engine.md): `virtio-vsock`, in `HypervisorFuzzTests`, fuzzes
  the engine's virtio socket device with the packets, receive and event buffers a driver gives it and the host's ends
  opening, giving, taking and closing, and checks that every packet it delivers is the host's and whole.
- Point 7 is amended by [ADR-0194](0194-cloud-clients-through-tailscale-funnel.md) on 2026-11-12: the targets
  `oauth-forms`, what cloud clients send the authorization server, and `cloud-http`, requests to the Funnel name's
  endpoint; `tailnet-http` also reads the authorization page's request, answer and poll for a cloud client, and
  `app-links` a cloud client's approval link.
- Point 7 is amended by [ADR-0191](0191-usb-devices-of-the-mac-in-virtualization-machines.md) on 2026-11-12:
  `usb-descriptors`, in `DomainFuzzTests`, reads a real USB device's device descriptor, configuration descriptor set
  and strings, as the worker reads a device the person gave OSMates.
- Point 7 is amended by [ADR-0192](0192-usb-devices-of-the-mac-on-the-engine.md) on 2026-11-12: `usb-passthrough`, in
  `HypervisorFuzzTests`, drives a device of the Mac's with every request and transfer a guest can send and every answer
  the Mac's stack can give. `xhci` reaches all 26 ports and 32 slots, and plugs and unplugs devices of the Mac's on
  ports 11 to 26 that answer at once, later with their port's wake, with a stall or with the bus's failure.
- Point 7 is amended by [ADR-0193](0193-accelerated-gpu-on-the-engine.md): `virtio-gpu-3d`, in
  `HypervisorFuzzTests`, fuzzes the engine's accelerated GPU through its transport, with virgl requests on both
  queues over a fake renderer, BAR 2 placed, moved and turned off, and the display event, and checks that the
  host-visible region's pages stay inside the high PCI window and leave the guest's addresses once the device stops.
- Point 7 is amended by [ADR-0202](0202-app-window-spike.md) on 2026-11-13: `agent-replies` gains `windows/watch`,
  the window list a Debug worker's app window spike reads, and the cut of each frame to the display.
- Point 7 is amended by [ADR-0198](0198-usb-camera-on-the-engine.md): `usb-video` fuzzes the camera with the guest's
  standard and UVC class requests of every length, probe and commit, bulk reads of any length and halts, between the
  person's changes, macOS's answers, the Mac's frames and a save, and checks every reply's length and that its own state
  restores. `xhci` reaches all 28 ports, the empty ports 11 and 12 among them, and plugs and unplugs devices of the
  Mac's on ports 13 to 28.
- Point 7 is amended by [ADR-0199](0199-fido-security-key-on-the-engine.md): `ctaphid` sends a security key reports on
  the broadcast channel and two of its own, with resets, and checks that every report it sends is 64 bytes;
  `ctap-cbor` checks that what the CBOR decoder takes encodes back to the same bytes; `ctap-commands` sends CTAP 2.1
  commands to an authenticator whose person answers from the input and checks each status and response;
  `usb-security-key` drives the HID device's requests and reports.
- Point 7 is amended by [ADR-0208](0208-isochronous-usb-devices-on-the-engine.md): `usb-passthrough` sends
  isochronous TDs to every declared endpoint and any address, completes the Mac's isochronous transfers with results
  and failures at frames the input sets, and has a Bluetooth adapter's and a camera's configurations.

Tests: `UnpackerFuzzTests`, `MCPFuzzTests`, `RemoteFuzzTests`, `DomainFuzzTests`, `ImagesFuzzTests`, `EgressFuzzTests`, `CredentialProxyFuzzTests`, `FuzzInputTests`, `FuzzMutatorTests`, `FuzzRunnerTests`, `FuzzCorpusTests`, `ThreatModelTests`, `HypervisorFuzzTests`, `HypervisorFuzzTests.virtqueue`, `HypervisorFuzzTests.xhci`, `XHCITests`, `USBMassStorageTests`, `XHCITests.aBufferAddressThatWrapsEndsTheTDWithATRBError`, `XHCITests.anOutBufferAddressThatWrapsEndsTheTDWithATRBError`, `XHCITests.anOutputContextOutsideMemoryIsRefused`, `XHCITests.anEventRingSegmentOutsideMemoryIsRefused`, `XHCITests.aLoopOfChainedTRBsStopsAtTheLimit`, `XHCITests.linkTRBsCountAgainstTheDoorbell`, `XHCITests.aControlDataStageGivesTheDeviceAtMostItsLength`, `USBMassStorageTests.aStatusReadShorterThanItsWrapperStalls`, `IntegrationTests.HypervisorEngine`, `FUSEFuzzTests`, `FUSEServerTests.survivesMalformedRequests`, `TPMFuzzTests`, `ApplicationFuzzTests`, `GuestAgentFuzzTests`, `FirmwareConfigurationTests.aReadPastAnItemZeroFillsInGuestMemory`, `VirtioGPUTests.refusesAResourceTooLargeToHold`, `VirtioPCITests.restoresFeaturesADriverWroteOutsideFeaturesOK`, `VirtioNetTests.restoresOffloadsADriverKeptAfterRewritingItsFeatures`, `VirtioPCITests.refusesQueueFlagsTheDriverDidNotTake`, `PresentationFuzzTests`, `gitignore::tests::many_stars_end_quickly`, `fuzzing::tests::pruned_wildmatch_agrees_with_the_reference`, `ImageChecksumTests.refusesFullwidthDigits`, `RecordingTrajectoryTests.leavesOutFilesNoRecordingMakes`, `RecordingFileReaderTests.refusesANameNoRecordingMakes`, `RecordingIndexTests.isOwnTakesItsForms`, `DiagnosticsTextTests.keepsWholeCharactersAtTheCut`, `MCPRequestIDTests.refusesARequestWhoseIDIsStillRunning`, `MCPRequestIDTests.refusesARequestWhoseCancelledCallHasNotEnded`, `SessionRecorderTests.closesOnlyTheCastsAndVideosUnderTheirOwnNames`, `FileRecordingStoreTests.readsAndAppendsOnlyPlainFiles`, `GuestAgentClientClipboardTests.refusesAnImageThatIsNotAPNG`, `FileRecordingStoreTests.measuresAVideoTheWorkerWrote`, `IntegrationTests.AgentCore`, `ApprovalTests.idFormat`, `JobIDTests.roundTripsAndRefusesOtherText`, `RecordingIDTests.formatsAndParses`, `ClipboardTests.refusesAStateThatCouldNotBeTheAgents`, `GuestHostCallTests.refusesWireValuesOutOfShape`, `GuestKeyboardLayoutTests.dropsEntriesItCannotUse`, `GuestTextTests.cutsBetweenCharactersAndOutsideEscapes`, `GuestRequestTests.checksProcessIdsWaitsAndChunks`, `GuestTunnelFramesTests.idsAreSixteenHexDigits`, `WindowsScreenTests.findsNothingWithoutAStopCodeLine`, `WorkspaceStreamTests.refusesAFileWithoutADigestOrACutBody`, `GuestAgentClientTests.aDigestInFullwidthDigitsClosesTheConnection`, `DeviceIdentifiersTests.serialPortTakesATestsIDs`, `ASCIIHexTests`, `IPv4AddressTests.rejectsMalformedText`, `MACAddressTests.rejectsMalformedText`, `NetworkSpecTests.refusesASubnetWithoutDigitsAfterItsSlash`, `PortForwardTests.parsesKeys`, `MacAccessibilityPaneTests.noVersionNamesNoPane`, `AuditChainTests.readsSeqsOfNamesAndHeadsAsDigitsOnly`, `WindowsKeyboardsTests.refusesMalformedLists`, `YAMLDocumentTests.takesHexDigitsAloneInAnEscapeAndOneSignBeforeANumber`, `TOMLDocumentTests.readsAnEscapeOnlyFromHexDigits`, `VMXFileTests.takesNoSignInANumberAnEscapeOrADevice`, `VMDKDescriptorTests.takesNoSignInAnIDOrANumber`, `ExpandingImageTests.takesNoSignInANumber`, `TarReaderTests.readsOctalDigitsAloneInANumberField`, `DebianArchiveTests.readsAMemberSizeOfDigitsAlone`, `ImageDownloadTests.readsA416sCompleteLengthAsDigitsAlone`, `VirtualMachineToolboxTests.refusesAModeThatIsNotOctal`, `AgentCommandLineTests.theCommandLineRefusesWhatNoToolTakes`, `FileReportOutboxTests.takesNoSignInANamesTime`, `URLSessionReportTransportTests.mapsEveryStatus`, `GuestAgentClientTests.cutsWhatGuestInfoNames`, `anInBufferOutsideMemoryEndsTheTDWithATRBError`, `aWriteThatDoesNotFitChangesNothing`, `theDataRegisterStopsAtTheEndOfItsItem`, `transfersGoOnFromTheOffset`, `aModernClientSeesAndDrivesAMachine`, `refusesPortsOutOfRangeAndMalformedText`, `AgentProtocol`, `Diagnostics/escapesTheConsole`.
