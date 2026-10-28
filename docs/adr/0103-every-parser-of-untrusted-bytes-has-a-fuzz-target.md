# ADR-0103: A threat model names each trust boundary, and every parser of untrusted bytes has a fuzz target

- Status: accepted. Roadmap SF-10, in three parts; part 1 is the threat model, the harness, `make fuzz` and the
  targets of the virtqueue, xHCI, the USB devices and NVMe. Amends:
  - [ADR-0006](0006-project-structure-and-tooling.md), layout and automation: `make fuzz` and
    `scripts/fetch-libfuzzer.sh`; the corpus in `Packages/OSMatesKit/Fuzz`; `make test` runs the fuzz suites in a
    second `swift test` after the unit tests. Part 3 adds a library beside the guest agent's executable and
    `osmates-agent/fuzz`, a cargo-fuzz crate on a nightly of its own that builds nothing OSMates ships.
  - Part 3 amends the evidence of [ADR-0090](0090-linux-machines-from-any-arm64-disk-image.md): `UnpackerFuzzTests`
    become the `qcow2`, `tar` and `xz` targets, with the same mutation counts and committed seeds.

  Point 7 is amended by [ADR-0099](0099-engine-machines-play-and-record-through-a-usb-audio-device.md): `xhci` takes
  Isoch TRBs, with OSMates Audio on port 9 and the isochronous scheduler's wakes on its clock, and `usb-audio` fuzzes
  that device and the machine's sound behind it.

  Points 3 and 7 are amended by [ADR-0102](0102-what-a-guest-made-reaches-agents-marked-bounded-and-apart.md):
  `guest-data`, in `MCPFuzzTests`, fuzzes the marks and bounds on guest text in MCP results, for guest text to people
  and models, and `FuzzCorpus.suites` names each module's targets, so a corpus folder no suite runs still fails.

  `tpm-crb` comes with [ADR-0105](0105-the-engines-tpm-is-a-crb-except-for-windows.md); point 7's `tpm-fifo` stays in
  part 2.
- Date: 2026-10-28
- Evidence:
  - Xcode 27.1 (27A9275): its toolchain's `usr/lib/clang/21.0.0/lib/darwin` has no `libclang_rt.fuzzer_osx.a`, and
    `swiftc -sanitize=fuzzer` is an "unsupported option" for `arm64-apple-macosx27.0.0`; Apple's developer forums
    confirmed in March 2026 that Xcode's clang has no libFuzzer. `swiftc` takes
    `-sanitize-coverage=edge,inline-8bit-counters,pc-table,trace-cmp` with `-sanitize=address`, and the
    AddressSanitizer runtime exports the coverage hooks. LLVM's libFuzzer documentation: `LLVMFuzzerRunDriver` for a
    process with its own main.
  - The spike passed. libfuzzer-sys 0.4.13's crate matched its crates.io SHA-256, and its `libfuzzer/` sources built
    with `xcrun clang++` into a `libFuzzer.a` that has `LLVMFuzzerRunDriver` and no `main`. The package linked with it
    under AddressSanitizer, and `make fuzz FUZZ_TARGETS=virtqueue FUZZ_SECONDS=60` printed "Loaded 1 modules (1141348
    inline 8-bit counters)"; coverage went from 423 at the corpus to 595 after 134,000 inputs, about 7,900 a second.
    Two steps were needed: AddressSanitizer strips `DYLD_INSERT_LIBRARIES` from the environment of the processes it
    starts, so an exit test's child stopped with "Interceptors are not working" until `ASAN_OPTIONS` held
    `strip_env=0`; and a trap on a thread of Swift's concurrency pool, which AddressSanitizer never saw start,
    reported "T-1" and "<empty stack>", while on a thread of the harness's own it named the file and line. That run
    stopped in 34 seconds at an arithmetic overflow, `Virtqueue.swift:53` in `usedEvent`, with the input written and
    the child's exit failing its test: the target had asked a disabled queue whether to notify, which no device does,
    so the target now returns chains as `VirtioPCIFunction.complete` does.
  - The demonstration, on a local branch that was never pushed and is deleted: with one xHCI fix undone at a time,
    `make fuzz FUZZ_TARGETS=xhci` stopped at the undone fault each time, with the input and the trap's stack in the
    kept standard error: the address wrap in `scatter` after about 83,000 inputs, the output context in
    `addressDevice` after about 13,000, the event ring segment in `isFull` after about 14,000; with the TRB count
    undone, `seed-looping-td` ended in an "allocation-size-too-big" in `fetchTD`. With the address-wrap fix undone and
    its input in the corpus, `make test`'s fuzz run failed the `xhci` case with the child's SIGTRAP, its input and its
    standard error attached, and `OSMATES_FUZZ_REPLAY` with `SWIFT_BACKTRACE=enable=yes` printed
    `XHCIController.scatter(_:into:at:)` at `XHCI.swift:1332:54`.
  - Unit tests: `FuzzInputTests`, `FuzzMutatorTests`, `FuzzRunnerTests` (a trap, a slow input, a replay past its
    limit, the corpus' order and a budget's end, each in an exit test's child; the targets and limits a campaign
    takes; the slots), `FuzzCorpusTests`, `ThreatModelTests`, `HypervisorFuzzTests` (`virtqueue`, `xhci`, `usb-hid`,
    `usb-serial`, `usb-storage`, `nvme-prp`, `nvme-commands`, and a target for every corpus), and in `XHCITests`
    `aBufferAddressThatWrapsEndsTheTDWithATRBError`, `anOutBufferAddressThatWrapsEndsTheTDWithATRBError`,
    `anInBufferOutsideMemoryEndsTheTDWithATRBError`, `anOutputContextOutsideMemoryIsRefused`,
    `anEventRingSegmentOutsideMemoryIsRefused`, `aLoopOfChainedTRBsStopsAtTheLimit`,
    `linkTRBsCountAgainstTheDoorbell` and `aControlDataStageGivesTheDeviceAtMostItsLength`; in `USBMassStorageTests`
    `aStatusReadShorterThanItsWrapperStalls`. Against the controller before this change the two address wraps, the
    output context and the event ring segment trapped; in `aLoopOfChainedTRBsStopsAtTheLimit` a doorbell took 2.05
    seconds and the TD of 2^16 + 1 TRBs completed; the doorbell of `linkTRBsCountAgainstTheDoorbell` had not returned
    after 150 seconds; the IN TDs outside RAM completed with Success; and the device took all 1.5 MiB of the control
    data stage.
  - `make fuzz FUZZ_SECONDS=60` on the merged tree with no finding on 2026-10-28, four targets at a time, inputs and
    libFuzzer's coverage at the end: `virtqueue` 356,628 and 612, `xhci` 39,009 and 4,258, `usb-hid` 401,815 and 976,
    `usb-serial` 371,551 and 1,037, `usb-storage` 296,260 and 2,057, `nvme-prp` 352,621 and 385, `nvme-commands` 2,613
    and 3,477, the last slow because each input starts the controller's threads and waits for its completions.
  - Findings, with their target and corpus file where they have one:
    - `xhci`, `crash-17d16ffd435b`: a buffer address near 2^64 in a TD of more than 1 MiB wrapped in `scatter` when
      its second part was written (`XHCITests.aBufferAddressThatWrapsEndsTheTDWithATRBError`).
    - `xhci`, `crash-b35135843fa5`, built by hand from reading: an OUT buffer address near 2^64 wrapped in `gather`
      in the second part of a TD, which the device took once the host read its status
      (`XHCITests.anOutBufferAddressThatWrapsEndsTheTDWithATRBError`). Its replay against the controller before the fix
      trapped in `gather`.
    - `xhci`, `crash-e4eee1dbd1e9`: an output context near 2^64 wrapped in `addressDevice`
      (`XHCITests.anOutputContextOutsideMemoryIsRefused`).
    - `xhci`, `crash-aa399eb16924`, built by hand from reading: a device context base array at
      `0xFFFF_FFFF_FFFF_FFC0` wrapped in `addressDevice` for slot 8
      (`XHCITests.anOutputContextOutsideMemoryIsRefused`). Its replay before the fix trapped there.
    - `xhci`, `crash-790c0d1ed36c`: an event ring segment near 2^64 wrapped in `isFull` once events came
      (`XHCITests.anEventRingSegmentOutsideMemoryIsRefused`).
    - `xhci`, `seed-looping-td`: a TD looping through a Link collected 2^16 passes of its TRBs, more than 512 MiB on
      the host (`XHCITests.aLoopOfChainedTRBsStopsAtTheLimit`). Reading found it; a 240-second run before the target
      could fill RAM with TRBs did not, so the target got that operation and this seed.
    - Review: Link TRBs, and walks that found no TD, cost a doorbell nothing, so TDs behind a chain of 65,534 Links on a
      ring that loops took about 2^32 TRB reads in one doorbell, with `registers` held against a stop or a snapshot.
      Every TRB fetched now counts, and Stop Endpoint's walk counts against its run of the command ring
      (`XHCITests.linkTRBsCountAgainstTheDoorbell`). The `xhci` target's 256 KiB of RAM and 8 KiB inputs cannot lay
      such a chain, and a wider encoding would change what the committed inputs mean, so the unit test alone holds it.
    - `xhci`, `crash-e7a5fa4947eb`, built by hand from review: a control OUT TD of 4,200 Data TRBs of 128 KiB over one
      buffer made the controller gather 550 MB for a request of 1 byte. The data stage now gives the device at most its
      wLength, as QEMU's devices take (`XHCITests.aControlDataStageGivesTheDeviceAtMostItsLength`). Its replay before
      the fix peaked at 599 MB.
    - `usb-storage`, `crash-5bf2adcbbdc5`, found by the first run of `make test`'s fuzz suites: the device sent its
      13-byte CSW to an IN transfer of fewer bytes, more than asked. It now stalls such a transfer and keeps the CSW,
      as QEMU's does (`USBMassStorageTests.aStatusReadShorterThanItsWrapperStalls`).
    - `usb-serial`, found by the first `make fuzz FUZZ_SECONDS=60`: the serial port's notification went whole to an
      interrupt IN transfer of fewer bytes. No change: a notification, like a HID report, goes whole and the controller
      keeps what the TD holds, as QEMU's HID devices cut a report to a short buffer; the guest loses the tail, the host
      nothing. The target checks an IN transfer's length for the DVD drive alone, whose CSW the host has to read
      whole, and the input stays out of the corpus.
    - Parts 2 and 3: to come with their targets.
  - Engine checks on a Windows machine and `IntegrationTests.HypervisorEngine`, with the optical disc's 4 MiB files: to
    come in the group run after this part merges.

## Context

The guest is untrusted ([ADR-0016](0016-guest-agent.md), [ADR-0043](0043-shared-folders.md)), but nothing listed where
untrusted bytes enter, which code reads them, in which process, and what a fault there costs. The image unpacker had
seeded mutations ([ADR-0090](0090-linux-machines-from-any-arm64-disk-image.md)), the FUSE server unseeded random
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
  machine's disk it grows ([ADR-0088](0088-a-stopped-machines-disk-grows-and-its-guests-volume-with-it.md)) and the
  guest's SSH host keys. A trap there fails the requests and jobs in flight ([ADR-0031](0031-jobs.md) point 9);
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
   inside the guest; guest text to people and models, which ADR-0102 (SF-11) owns. For each it says what crosses,
   which code reads it, the process and thread, what a crash costs, what code execution would give, the controls and
   their ADRs, and what is left.
2. **Parsers.** Its table has a row for every parser of untrusted bytes with its fuzz target, or `none:` and why:
   Apple's code, a peer that is OSMates' own program, bytes authenticated before they are read, bytes passed on
   unread, a fixed decode that needs a vCPU, or a format only OSMates or a library it links writes. `Not yet fuzzed`
   names the parsers of parts and items not merged yet, each under its roadmap code. `ThreatModelTests` checks the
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
     it; a watchdog aborts an input past its limit, in the child and in a replay. A failed check is a `fatalError`
     naming the property. When the child fails, the parent records the input and the end of the standard error as
     attachments, the input as base64 in the issue when it is at most 4 KiB, a copy under
     `.build/fuzz/findings/<target>/` in `make fuzz`, and `OSMATES_FUZZ_REPLAY=<target>:<file>`, which runs it again in
     the test process. `make test` sets `SWIFT_BACKTRACE=enable=yes`, so a child that traps prints its file and line.
   - Each input builds its devices and ends at the barrier they already have for snapshots and stop, so a fault on a
     device's own thread falls inside its input; the DVD drive's reads end before the next operation.
4. **Coverage.** `make fuzz` builds libFuzzer from the copy of LLVM's sources in libfuzzer-sys 0.4.13, the version part
   3's fuzz crate pins, with Xcode's clang (`scripts/fetch-libfuzzer.sh`), and links it into an AddressSanitizer build
   whose Swift is compiled with `-sanitize-coverage=edge,inline-8bit-counters,pc-table,trace-cmp`. The exit test's child
   hands the target to `LLVMFuzzerRunDriver`. libFuzzer's own timer acts only on the thread that started it, which
   SIGALRM never reaches in the child, so libFuzzer gets `-timeout=0` and the harness's watchdog is the limit for one
   input under both engines. `ASAN_OPTIONS` holds `strip_env=0`, so the child keeps the runtime its parent was started
   with, and `handle_sigtrap=1`, so a Swift trap is reported with its stack. `make test` uses the harness's own mutation
   without coverage, so it needs no download.
5. **Budgets.** `make test` runs the unit tests first, then, in a second `swift test` on the same build, replays every
   corpus and runs a fixed number of mutations per Swift target from a seed of its name: 400, and in part 3 10,000,
   5,000 and 5,000 for `qcow2`, `tar` and `xz`, as `UnpackerFuzzTests` run now. Its time limits are watchdogs: 5 seconds
   an input. `make fuzz` runs each target `FUZZ_SECONDS`, 60 by default, at most 10 seconds an input, with a seed it
   prints or `OSMATES_FUZZ_SEED`; `FUZZ_TARGETS` picks targets, each of which needs its corpus folder, and `FUZZ_JOBS`
   how many run at once. An allocation over 512 MiB, twice the largest a device makes by design, is a finding.
6. **Corpus.** `Packages/OSMatesKit/Fuzz/<target>/` holds `seed-*` files, which `OSMATES_FUZZ_WRITE_SEEDS=1` writes
   from each target's seeds and writes again when an encoding changes, and `crash-<12 hex digits of SHA-256>` files of
   fixed findings, which are only added. Git treats them as binary.
7. **Targets.** By boundary, with the part that adds each:
   - Guest to the worker's device models: `virtqueue`, `xhci` (registers, command ring, device context base array,
     contexts, transfer rings, event ring segments, with the machine's USB devices), `usb-hid`, `usb-serial`,
     `usb-storage` (Bulk-Only and SCSI), `nvme-prp` (PRP lists, DSM ranges), `nvme-commands` (part 1); `virtio-pci`,
     `virtio-net` (frames from the network too), `virtio-gpu`, `virtio-fs`, `mmio` (PL011, PL031, flash, generic event
     device, power supply, PCI host), `fw-cfg` (and ramfb's configuration), `tpm-fifo`, `tpm-commands` (libtpms as
     OSMates links it), `console-faults` (part 2).
   - Guest agent to the host: `agent-frames`, `agent-replies` (every reply and its bytes, through a scripted agent),
     `workspace-stream` (and the patch made from it), `ssh-host-key` (part 2).
   - The guest's files and disks on the Mac: `gpt` (part 2).
   - Downloaded images and signatures, and images handed over: `qcow2`, `tar`, `xz`, `efi-boot-check`, `openpgp`,
     `image-checksums` (digests, checksum lists, `InRelease` and `Packages`) (part 3).
   - MCP clients: `mcp-messages`, `user-data`. Other local programs: `app-links` (`osmates://`), `license-file`
     (part 3).
   - Inside the guest, in the agent: `agent_frame`, `agent_helper_wire`, `agent_gitignore`, `agent_dib` (part 3).
8. **Guest agent.** In part 3 the crate gets a library with `protocol`, the helper's wire, `gitignore`, and the
   clipboard's formats and limits, which the executable uses; `fuzzing`, the targets' bodies, compiles only under
   `cfg(fuzzing)` or in tests. `osmates-agent/fuzz` is a cargo-fuzz crate, a workspace of its own on the nightly its
   `rust-toolchain.toml` pins, with its corpus in `fuzz/corpus/<target>/`. `cargo test` replays that corpus on the
   pinned stable. `make fuzz` installs the pinned cargo-fuzz into `.build/cargo-fuzz` and runs each target with
   libFuzzer's `-max_total_time` and `-timeout=10`, the committed corpus read only, new inputs and findings under
   `.build/fuzz/agent`.
9. **Findings.** A finding is fixed in the part that finds it, with its input as a `crash-*` file and a unit test when
   the guest sees the change. The device answers as it already answers the nearest case, else as hardware or QEMU does:
   an address that wraps past 2^64 is outside guest RAM, so a transfer gets TRB Error, as one whose buffer is outside
   RAM does in either direction, an output context gets Parameter Error and an event ring segment is refused as one of a
   bad size is; a doorbell, a port's resume or wake, and a scheduled check each fetch at most 2^16 TRBs, Link TRBs among
   them, and Stop Endpoint's walk counts against its run of the command ring; a control transfer gives its device at
   most its wLength, as QEMU's do; the DVD drive stalls an IN transfer too short for its CSW; in part 2 fw_cfg
   zero-fills past an item in guest memory and refuses a write that does not fit before reading guest memory, as QEMU
   does. A finding that takes more than a day becomes an FX item.
10. **CI.** Pull requests run `make test`, with its replays and fixed mutations, on the pinned stable Rust; no nightly
    and no libFuzzer download runs in them. Scheduled fuzzing on hosted runners waits for the public repository
    (RL-14), where they cost nothing. `make fuzz FUZZ_SECONDS=60` is a host gate of this item and of any later item
    that touches a parser in the table.
11. **Copy once, check once.** Device code copies a guest structure once and checks the copy, as `NVMeCommand`, `TRB`
    and the virtqueue's descriptors do, and checks a guest address lies in RAM with its whole extent when it takes
    it; arithmetic on one not yet checked uses `addingReportingOverflow`. The targets run on one thread and cannot
    find a value the guest changes between two reads.
12. **ImageIO.** In part 3 the worker decodes an MCP client's clipboard image with `kCGImageSourceAllowableTypes` set
    to PNG, so the client's bytes reach ImageIO's PNG reader alone.

## Consequences

- A trap in a parser fails one test with its input and its standard error, in CI too, not the whole run.
- `make test` takes longer, all of it after the unit tests: on 2026-10-28, with other builds on the Mac, its Swift tests
  took 199 seconds where main's took 140 on the same build, the second run 53 of them, `UnpackerFuzzTests` among them.
- `make fuzz` downloads libfuzzer-sys' crate and builds libFuzzer on first use, builds the package again with
  AddressSanitizer and coverage, and from part 3 needs a nightly Rust and cargo-fuzz, which it installs into `.build`.
- AddressSanitizer covers OSMates' Swift and the agent's Rust, not libtpms and libcrypto, which come prebuilt;
  libtpms is fuzzed upstream in OSS-Fuzz.
- The worker without App Sandbox stays the main residual risk, which the threat model says, with files from a guest
  that carry no quarantine (SF-13) and the root agent on paths unprivileged guest users can write.
- From part 3 the agent's executable reaches its parsers through the library; its behaviour does not change.

## Not chosen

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
- App Sandbox for the worker, and quarantine on files from a guest, here: changes of their own (SF-13 for the
  second).
