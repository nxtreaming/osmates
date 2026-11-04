# ADR-0103: A threat model names each trust boundary, and every parser of untrusted bytes has a fuzz target

- Status: accepted. Roadmap SF-10, in three parts; part 1 is the threat model, the harness, `make fuzz` and the
  targets of the virtqueue, xHCI, the USB devices and NVMe; part 2 the rest of the engine's devices, the host's side
  of the agent protocol, the workspace stream, SSH host keys and a macOS disk's GPT, with fw_cfg's DMA as QEMU's.
  Part 3 is the images, signatures and checksums, user-data, MCP messages and links, a recording's cast writer and
  index, the diagnostics' text, ImageIO held to PNG for an MCP client's image, and the guest agent's library with its
  cargo-fuzz targets.
  Amends:
  - [ADR-0006](0006-project-structure-and-tooling.md), layout and automation: `make fuzz` and
    `scripts/fetch-libfuzzer.sh`; the corpus in `Packages/OSMatesKit/Fuzz`; `make test` runs the fuzz suites in a
    second `swift test` after the unit tests. Part 3 adds a library beside the guest agent's executable and
    `osmates-agent/fuzz`, a cargo-fuzz crate on a nightly of its own that builds nothing OSMates ships.
  - Part 3 amends the evidence of [ADR-0090](0090-linux-machines-from-any-arm64-disk-image.md): `UnpackerFuzzTests`
    become the `qcow2`, `tar` and `xz` targets, with the same mutation counts and committed seeds.
  - Point 7 is amended by
    [ADR-0115](0115-a-windows-iso-is-read-before-its-copy-and-installs-the-edition-region-keyboards-and-zone-chosen.md):
    the targets `udf` and `wim-image-list` read the ISOs handed over.
  - [ADR-0129](0129-files-a-guest-hands-the-mac-arrive-quarantined-as-downloads-do.md) quarantines files from a guest,
    which the consequences and Not chosen below leave to SF-13.
  - Part 3 amends point 8 of [ADR-0082](0082-workspaces-and-shares-on-virtualization.md): the agent reads a folder's
    `.gitignore` and `.git/info/exclude` without a link at the last name, only as a plain file, through plain folders
    for `info/exclude`, and not past 100 MiB, and its wildmatch prunes as git's does; points 10 and 16 of
    [ADR-0101](0101-an-agents-session-is-recorded-beside-the-audit-trail.md): an index line naming a file no recording
    makes is left out (point 16), and the next `osmatesd` ends a cast or a video only under the name it gives it
    (point 10); and
    [ADR-0012](0012-mcp-server.md): a request whose id is still running, or cancelled and not yet ended, is refused.

  Point 7 is amended by [ADR-0099](0099-engine-machines-play-and-record-through-a-usb-audio-device.md): `xhci` takes
  Isoch TRBs, with OSMates Audio on port 9 and the isochronous scheduler's wakes on its clock, and `usb-audio` fuzzes
  that device and the machine's sound behind it.

  Points 3 and 7 are amended by [ADR-0102](0102-what-a-guest-made-reaches-agents-marked-bounded-and-apart.md):
  `guest-data`, in `MCPFuzzTests`, fuzzes the marks and bounds on guest text in MCP results, for guest text to people
  and models, and `FuzzCorpus.suites` names each module's targets, so a corpus folder no suite runs still fails.

  `tpm-crb` comes with [ADR-0105](0105-the-engines-tpm-is-a-crb-except-for-windows.md); point 7's `tpm-fifo` stays in
  part 2.

  Point 7 is amended by [ADR-0107](0107-agents-have-a-window-of-their-own-and-each-machines-settings-say-which-agents-may-use-it.md): `cast-text`, in
  `DomainFuzzTests`, fuzzes a recording's casts on their way to the app.

  Point 7 is amended by
  [ADR-0113](0113-engine-wheels-turn-by-parts-of-a-notch-and-capture-pointer-holds-a-relative-mouse.md): `usb-hid` picks
  the keyboard, the tablet or the mouse and has seeds for feature reports, and `xhci`'s machine has the mouse on port
  10.
  Point 7 is amended by
  [ADR-0131](0131-programs-in-a-guest-may-ask-for-their-machines-snapshots-reverts-and-restarts.md): the agent's target
  `agent_host_request`, among part 3's; until then `cargo test` replays its corpus, and `agent-replies` gains
  `host/next` replies. Part 3 added it and moved that corpus to `osmates-agent/fuzz/corpus/agent_host_request`.
  Point 7 is amended by [ADR-0117](0117-a-windows-machine-from-another-app-keeps-its-system-uuid.md): targets `vmdk`,
  `expanding-disk` and `machine-bundle` in `ImagesFuzzTests`, and `efi-boot-check` in `DomainFuzzTests`.
  Point 7 is amended by
  [ADR-0141](0141-the-license-file-is-withdrawn-and-osmates-says-nothing-about-payment-until-paid-editions-are-decided.md):
  part 3 has no `license-file` target, as no license file is read.
  Point 7 is amended by
  [ADR-0147](0147-linux-and-macos-machines-from-other-apps-come-in-by-their-disks-and-disks-go-out-as-raw-or-qcow2.md)
  on 2026-11-03: `machine-bundle` takes an Apple backend's config.plist, the VM.bundle layout, other disks, saved states
  and layers beside a disk, with Virtualization.framework's initializers stubbed out, and `efi-boot-check` runs the
  import's whole detection order, a macOS disk among its seeds.
  Points 2, 7 and 8 are amended by
  [ADR-0146](0146-agents-read-a-linux-desktops-controls-through-at-spi-in-a-helper-that-runs-as-the-signed-in-user.md):
  a parser that runs as the account whose programs write its bytes, and whose results reach a more privileged process
  only across a boundary with its own target, may have no target of its own, as zbus's reading of D-Bus headers in the
  Linux session helper; the agent's target `agent_atspi_replies` reads AT-SPI's replies through the walk; the library
  gains `tree`, the walk and AT-SPI's rules, and the `fuzz` feature, which the fuzz crate turns on for zvariant; and
  `agent-replies` gains trees without a display.
  Point 9 is amended on 2026-11-03 (roadmap FX-118): every hex field from outside is ASCII hex, not only a digest,
  since `Character.isHexDigit` also takes the fullwidth digits and letters: the ids of jobs, questions, recordings,
  tunnels, guest programs and guest calls, the clipboard's, a file's and the workspace stream's digests, a layout's
  HKL, a stop code, a test's USB IDs, and the digits of an escape a cut keeps whole. Each parser keeps its case rule.
  `guest-data`'s oracle takes the same rule and gains the seed `fullwidth-escapes`.
  Point 9 is amended on 2026-11-03 (roadmap FX-125): a number in text from outside is ASCII digits without a sign,
  checked through `isASCIIHex` or `isASCIIDigits(radix:)` before `init?(_:radix:)`, which takes a leading `+` or `-`,
  and `-0` as zero for an unsigned type: a MAC address, an IPv4 address and a subnet's prefix, a port forward's key,
  the macOS version the agent names, the seq of an audit file's name and of a logged head, an input language's LCID,
  the escapes of a client's YAML and TOML, a VMX file's UUID, `|XX` escapes, CPUs, memory and devices, a VMDK
  descriptor's CIDs and extents, a DiskDescriptor.xml's numbers, a tar's number fields, an ar member's size, a 416's
  `Content-Range`, `vm_write_file`'s mode, the size of `osmates agent resize`, the time in a report outbox's file name
  and the reports endpoint's `Retry-After`. A YAML number keeps its one sign. `agent-replies`, `vmdk`,
  `expanding-disk`, `machine-bundle` and `tar` gain a seed with a sign.
  Point 8 is amended by
  [ADR-0145](0145-a-windows-sign-in-types-once-the-login-screens-password-box-has-the-keyboard.md): the library gains
  `logon_wire`, the request and answer of the Windows login screen's helper, and `agent_helper_wire` reads every frame
  through them, also past a frame that ends a resident helper's calls.
  Point 7 is amended by
  [ADR-0086](0086-egress-is-filtered-in-the-worker-and-on-virtualization-only-while-a-policy-limits-it.md)
  on 2026-11-03: `egress-frames`, `egress-dns`, `egress-tls-hello` and `egress-http-requests`, in `EgressFuzzTests`,
  read what the worker's egress filter reads from the guest and the network.
  Amended by [ADR-0150](0150-mcp-clients-on-this-mac-reach-osmates-over-http-through-osmates-remoted.md) on 2026-11-04:
  the fuzz target `mcp-http`, requests to `osmates-remoted`'s MCP endpoint through the screen, the bearer and the checks
  of a POST, a GET and a DELETE. A request's Content-Length and an Accept quality take no sign, as point 9 says.
  Amended by [ADR-0151](0151-the-persons-macs-pair-on-this-network-and-an-agent-drives-another-macs-machines.md) on 2026-11-04: the fuzz targets `pairing-message` and `device-message` for the device
  protocol's frames.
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
  - Engine checks on a Windows machine and `IntegrationTests.HypervisorEngine`, with the optical disc's 4 MiB files: to
    come in the group run after this part merges.
  - Part 2's targets, each in the suite of the module whose code it reads: `virtio-pci`, `virtio-net`, `virtio-gpu`,
    `mmio`, `fw-cfg` and `tpm-fifo` in `HypervisorFuzzTests`, `tpm-fifo` with `tpm-crb`'s stand-in TPM; `virtio-fs` in
    `FUSEFuzzTests`, which replaces `FUSEServerTests.survivesMalformedRequests` and its unseeded random requests, and
    checks after each input that INIT completes and nothing outside the share changed in the folder that holds it,
    contents, modes, owners or times; `tpm-commands` in `TPMFuzzTests`; `console-faults` in `ApplicationFuzzTests`;
    `agent-frames` and `agent-replies` in `GuestAgentFuzzTests`; `workspace-stream`, `ssh-host-key` and `gpt` in
    `DomainFuzzTests`. Their corpus holds 61 seeds and 5 fixed findings. `FuzzCorpus.suites` names the six suites'
    targets.
  - Part 2's unit tests: `FirmwareConfigurationTests.aReadPastAnItemZeroFillsInGuestMemory`,
    `aWriteThatDoesNotFitChangesNothing`, `theDataRegisterStopsAtTheEndOfItsItem` and `transfersGoOnFromTheOffset`;
    `VirtioGPUTests.refusesAResourceTooLargeToHold`; `VirtioPCITests.restoresFeaturesADriverWroteOutsideFeaturesOK`
    and `refusesQueueFlagsTheDriverDidNotTake`; `VirtioNetTests.restoresOffloadsADriverKeptAfterRewritingItsFeatures`.
    Against the devices before this part, fw_cfg's offset was 32,768, 64 and 16 where it is 16, 16 and 4, and a
    restore took an offset past its item; the GPU's first request trapped; the transport's restore threw, and so did
    virtio-net's.
  - The demonstration, on a local branch that was never pushed and is deleted: with `FirmwareConfiguration.swift` as
    on main, `make fuzz FUZZ_TARGETS=fw-cfg` stopped in 2 seconds on `seed-generation`, a DMA read of 8 KiB from the
    4 KiB `etc/vmgenid_guid`: "fw-cfg: the offset 8192 passed the end of item 33". With the read's fix alone undone,
    it stopped after about 600 inputs at an "allocation-size-too-big" of 0x6e6e8000 bytes in `Data(count:)`,
    `FirmwareConfiguration.swift:160`, with the input written (`crash-c984b5749c64`).
  - `make fuzz FUZZ_SECONDS=60` on part 2's tree with no finding on 2026-10-29, the 23 targets main had then (before
    `tpm-crb`), four at a time with `UnpackerFuzzTests`, at a load of 80 to 150 from other builds; part 2's inputs and
    libFuzzer's coverage at the end:
    `virtio-pci` 12,224 and 1,744, `virtio-net` 9,371 and 3,178, `virtio-gpu` 5,891 and 2,846, `mmio` 15,890 and 1,842,
    `fw-cfg` 106,528 and 959, `tpm-fifo` 371,597 and 689, `virtio-fs` 22,640 and 4,354, `tpm-commands` 12,472 and 393,
    `console-faults` 4,098 and 441, `agent-frames` 336,811 and 233, `agent-replies` 15,393 and 7,141,
    `workspace-stream` 166,486 and 1,219, `ssh-host-key` 277,510 and 171, `gpt` 7,091 and 1,045. The run before it,
    at a load of 90 to 170, failed `UnpackerFuzzTests` on their 3-minute limits beside four children under
    AddressSanitizer; alone they took 24 seconds, and 22 in this run.
  - After review's fixes, `make fuzz FUZZ_SECONDS=60` of the targets they touched, `tpm-crb` among them for the stand-in
    TPM it now shares, with no finding on 2026-10-29 at a load of 13 to 25 from other builds: `virtio-net` 8,687 and
    3,249, `virtio-gpu` 4,054 and 2,751, `virtio-pci` 5,175 and 1,681, `fw-cfg` 98,576 and 960, `tpm-fifo` 133,158 and
    697, `tpm-crb` 5,581 and 602, `virtio-fs` 19,113 and 4,336, `ssh-host-key` 214,588 and 171.
  - Part 2's findings, with their target and corpus file:
    - `fw-cfg`, `crash-c984b5749c64`, and `crash-1d71afd8228e`, the bytes of `seed-generation`: a DMA read made
      `Data(count:)` of the guest's 32-bit length, up to 4 GiB of host memory, and the offset moved by the guest's
      length on a read, a skip and a failed write, and by the width on a data register read, past the item's end, where
      a restore then took it. Reading found the write's other fault: it copied the guest's bytes before checking that
      they fit. As QEMU's fw_cfg_dma_transfer, a read now writes what is left of the item and zeros past it in guest
      memory, and fails without writing when its range leaves RAM; a write reads guest memory only into a writable item
      that holds all of it; the offset moves only through the item's bytes, and a restore takes no offset past its item.
    - `virtio-gpu`, `crash-039aa4259489`, found by the first `make fuzz`: RESOURCE_CREATE_2D multiplied the guest's
      32-bit width and height, which overflowed and trapped at `VirtioGPU.swift:394`. Each side is now at most 16,384,
      the bound a restore already kept, before their product; a larger one gets
      VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER, as a width of 0 does. A side over it had also saved a state that the
      GPU's restore refused.
    - `virtio-pci`, `crash-2b70d5d6a2a9`, found by the first fuzz run of `make test`: a driver that wrote features the
      device lacks, which FEATURES_OK then refused, left a state that the device's own restore refused, so a snapshot
      of that machine could not be restored. While FEATURES_OK does not hold, a restore now takes the driver's features
      as written and checks a queue's indirect and event-index flags against what the device offered, since a driver
      may clear FEATURES_OK after the device took them; while it holds, against the driver's features
      (`VirtioPCITests.refusesQueueFlagsTheDriverDidNotTake`, from review).
    - `virtio-net`, `crash-4514d410b98b`, built by hand from review: a driver that cleared FEATURES_OK after DRIVER_OK
      and wrote features without its guest offloads kept those offloads, with FEATURES_OK set again on VERSION_1 or not,
      and the device's restore checked them against the new features and refused the state. The `virtio-net` and
      `virtio-gpu` targets let any refused restore pass and went on with the saved device, so neither could report it. A
      restore now takes any guest offload the device has
      (`VirtioNetTests.restoresOffloadsADriverKeptAfterRewritingItsFeatures`). The `virtio-gpu` target fails on any
      refused restore, and `virtio-net` on any but that of a receive buffer whose descriptors the guest changed after
      the device took it (point 9), whose head it leaves out of the state it restores. Before the fix, the input's
      replay stopped at that check: "the virtio network device has offloads or buffers its driver did not give".
    - The harness, found by the first `make fuzz`: `virtio-fs` ran out of memory after about 20,000 inputs, as what
      Foundation autoreleased on the fuzz thread, the temporary folders' enumerators among it, was never released;
      each input now runs in an autorelease pool. `agent-replies` waited 10 seconds on a reply cut short, as the
      scripted agent waited for a request that the host, waiting for the rest of the reply until the request's
      deadline, never sent; the agent now hangs up once no request follows a reply within 250 ms. The first full
      `make fuzz` trapped in `MacOSDiskLayout.growthPlan`, `GUIDPartitionTable.swift:336`: the `gpt` target's new size
      had wrapped past 2^64 to 1 MiB, smaller than the disk, which `DiskGrowth.validate` never lets a growth ask for;
      the target now asks as the library does. None of these inputs is a fault of OSMates', so none joins the corpus.
  - Engine checks of part 2 on a Windows machine, `IntegrationTests.HypervisorEngine`, and the agent's host side on
    Debian: to come in the group run after this part merges.
  - Part 3's probes, on this Mac with no guest, on 2026-11-02:
    - nightly-pin: `cargo install cargo-fuzz --version 0.13.2 --locked` into `.build/cargo-fuzz`; `rustup toolchain
      install` in `osmates-agent/fuzz` took `nightly-2026-11-01` (rustc 1.101.0-nightly f9ceb4a4d 2026-10-31);
      `cargo fuzz build` from that folder ran that nightly's rustc with `-Zsanitizer=address` and `--cfg fuzzing`, built
      libFuzzer of libfuzzer-sys 0.4.13 with Xcode 27.1's clang 21.0.0, and linked the five targets in 33 seconds;
      `cargo fuzz run agent_frame -- -runs=1000` reached coverage 592 in 3 seconds. The Makefile names no channel. The
      first `rustup toolchain install` also updated rustup itself, 1.29.1 to 1.29.2, so `make fuzz` passes
      `--no-self-update`.
    - make-test-budget: in Consequences.
    - mcp-waits: every tool call still waiting 100 ms after it was sent, at its largest wait, returned within 3 ms of
      `notifications/cancelled`, on a stopped and on a running fake machine: `vm_create`, `vm_grow_disk`, `vm_start`
      (also of a machine whose worker never checks in), `vm_suspend`, `vm_events` with and without a machine,
      `vm_revert`, `vm_exec` with `timeout_seconds` 3,600, `vm_push`, `vm_pull`, `vm_workspace_push`,
      `vm_workspace_diff`, and `job_status` and `job_output` of a running start; the start jobs ended within 26 ms of
      `cancelJob`. `screen_wait` and the element tools wait in the worker, whose fake answers at once, and
      `control_acquire` waits only for an agent's session. No wait ignored cancellation, so `mcp-messages` keeps every
      wait in its range and no FX item was needed.
  - Part 3's targets, with their seeds: `qcow2` (3), `tar` (1), `xz` (1), `openpgp` (5) in `ImagesFuzzTests`;
    `image-checksums` (6), `user-data` (7), `cast-writer` (6), `diagnostics-text` (5) in `DomainFuzzTests`, and
    `efi-boot-check`'s FAT16 and FAT32 Linux disks (4 more seeds); `recording-index` (5) in `ApplicationFuzzTests`;
    `mcp-messages` (11) in `MCPFuzzTests`; `app-links` (9) in the new `PresentationFuzzTests`; and in
    `osmates-agent/fuzz` `agent_frame` (5), `agent_helper_wire` (4), `agent_gitignore` (3), `agent_dib` (5) and
    `agent_host_request` (19, the frames `tests/fixtures/host-requests` held, byte for byte). Each seed was checked to
    reach its parser: the three cleartext and detached fixtures verify, and the FAT16 and FAT32 disks pass the boot
    check. `UnpackerFuzzTests` and the agent's fixture folder are gone.
  - `make fuzz FUZZ_SECONDS=60` of all 48 targets on part 3's tree after review's fixes, `crash-1f22c65a92c6` in the
    corpus, with no finding on 2026-11-02, four Swift children at a time, then the agent's five one after another from
    their committed corpus alone, at a 1-minute load of 3 to 48 (48 during the AddressSanitizer build) from other
    builds; part 3's inputs and libFuzzer's coverage at the end: `qcow2` 13,597 and 801, `tar` 5,618 and 1,203, `xz`
    11,226 and 979, `openpgp` 11,134 and 693, `image-checksums` 247,403 and 359, `user-data` 467,902 and 608,
    `cast-writer` 107,182 and 899, `diagnostics-text` 11,795 and 1,607, `recording-index` 156,550 and 2,317,
    `mcp-messages` 1,688 and 18,270, the slowest as each input starts a supervisor and waits for its calls, `app-links`
    475,580 and 461, and `efi-boot-check` with its FAT16 and FAT32 disks 4,779 and 1,169; `agent_frame` 6,792,789 and
    1,432, `agent_helper_wire` 6,095,272 and 2,048, `agent_gitignore` 1,469,019 and 520, `agent_dib` 10,994,750 and 248,
    `agent_host_request` 8,821,646 and 1,699.
  - Part 3's findings and fixes:
    - `agent_gitignore`, `crash-22a2a03d52ea`: 16 `*a` and a `*b` against 200 `a` tried every split of the text; the
      wildmatch now stops on git's aborts (`gitignore::tests::many_stars_end_quickly`, and
      `fuzzing::tests::pruned_wildmatch_agrees_with_the_reference` over the gitignore tests' patterns and paths). With
      the gitignore module as on main, `cargo test` failed `replays_every_corpus` on that file at its 10-second limit,
      and `make fuzz FUZZ_TARGETS=agent_gitignore FUZZ_SECONDS=30` with only the committed corpus printed "ALARM:
      working on the last Unit for 11 seconds" and "libFuzzer: timeout", wrote that file's bytes as `timeout-*` to
      `.build/fuzz/agent/findings/agent_gitignore/`, and exited 2 after cargo-fuzz's exit status 70; with the inputs
      the 60-second run had kept it first timed out on one of those, of 161 bytes.
    - The workspace walk read `.gitignore` and `.git/info/exclude` with `fs::read`, through a link, without a bound,
      and waiting on a FIFO until the host's minute of silence ended the diff (`workspace::tests::
      a_linked_gitignore_is_not_read`, `a_linked_git_folder_keeps_its_exclude_unread`, `a_fifo_gitignore_does_not_block`
      on a thread joined within 10 seconds, `rules_past_the_limit_are_not_read` at a 4-byte limit). No target reads the
      walk, so it has no corpus file.
    - `image-checksums`, `crash-e7ca8520333c`: a sha256sum line whose digest had one fullwidth digit was found, and
      failed only once the whole image had downloaded (`ImageChecksumTests.refusesFullwidthDigits`).
    - `recording-index`, `crash-a746a21650c8`: an index line naming `screens/../../outside.png` reached the
      trajectory and the export's files (`RecordingTrajectoryTests.leavesOutFilesNoRecordingMakes`,
      `RecordingFileReaderTests.refusesANameNoRecordingMakes`, `RecordingIndexTests.isOwnTakesTheFourForms`).
    - `diagnostics-text`, `crash-4abce94ade82`: a last line of two-byte characters longer than the limit started with
      U+FFFD past the limit (`DiagnosticsTextTests.keepsWholeCharactersAtTheCut`).
    - `mcp-messages`, `crash-91a9abdc84b2`: a second request under a running id took the first's place, which then
      neither a cancellation nor `finish()` reached (`MCPRequestIDTests.refusesARequestWhoseIDIsStillRunning`).
    - `mcp-messages`, `crash-1f22c65a92c6`, found in review: a cancel takes an id out of the running requests before
      its call ends, so a request under it ran, and the first call's end then dropped the second's place; a cancelled
      id now stays taken until its call ends, and a cancelled call that meets the next build is not handed over
      (`MCPRequestIDTests.refusesARequestWhoseCancelledCallHasNotEnded`, with a toolbox that holds a cancelled call).
    - `osmatesd`'s close of a recording left open, found in review: it appended to and hashed whatever `file` a cast or
      video line of the index named, `../` and a pipe among them. It now ends only `RecordingFiles.cast(job)` and names
      `RecordingFiles.isOwn` takes, and `FileRecordingStore` reads and appends only a plain file, without a link at its
      name and without waiting (`SessionRecorderTests.closesOnlyTheCastsAndVideosUnderTheirOwnNames`,
      `FileRecordingStoreTests.readsAndAppendsOnlyPlainFiles`). No target reads osmatesd's close, so it has no corpus
      file.
    - The harness, found by the first run of `mcp-messages`: its seed `duplicate-id` ran into the watchdog, as the
      target took an id with one answer as answered and cancelled nothing; it now cancels an id with fewer answers
      than requests. Not a fault of OSMates', so no corpus file.
    - ImageIO held to PNG: `GuestAgentClientClipboardTests.refusesAnImageThatIsNotAPNG`.
  - The demonstration, in the worktree and restored after: with the digest check, `newest`'s cut,
    `RecordingFiles.isOwn`, the MCP id check and the PNG-only decode undone at once, `make test`'s fuzz run failed
    `image-checksums`, `diagnostics-text` and `recording-index` on their `crash-*` files with the property each names,
    and `mcp-messages` on its file at the 5-second watchdog, and the unit tests above failed,
    `refusesAnImageThatIsNotAPNG` for TIFF, GIF and JPEG. With the cancelled ids, the close's name checks and the
    plain-file reads undone, `OSMATES_FUZZ_REPLAY` of `crash-1f22c65a92c6` ran into the 10-second watchdog three times
    in three, and the three tests named for them failed, as did `FileRecordingStoreTests.measuresAVideoTheWorkerWrote`,
    which now expects a link at a video's name to be refused.
  - Part 3's guest checks, group run 9 on main `bcc43a5b` (2026-11-02), one guest at a time: on library Debian 13
    machines, `IntegrationTests.AgentCore` 18 of 18 in 1,083 seconds, its workspace tests among them;
    `AgentProtocol` 2 of 2 when run again alone, after one failure of `aModernClientSeesAndDrivesAMachine` at
    `AgentProtocolTests.swift:98` (the yellow square at y 69, not 50); `Recording/recordsAnAgentsSessionAndExportsIt`
    and `Diagnostics/escapesTheConsole` pass. On a fresh clone of `winbase-d692b89`, the steps `agent`,
    `agent-update` (the agent went from 4622b3bf to fcf00dc1), `clipboard` and `workspace` pass, `workspace` with its
    known issue for a clone without Git for Windows; the agent's Windows unit tests on that clone: 293 passed, 0
    failed, 11 ignored, `clipboard::windows::tests` (14), `host::listen_windows::tests` (10) and
    `workspace::windows_tests::a_link_file_holding_its_target_is_unchanged` among them.
  - Point 9's note of 2026-11-03: `ApprovalTests.idFormat`, `JobIDTests.roundTripsAndRefusesOtherText`,
    `RecordingIDTests.formatsAndParses`, `ClipboardTests.refusesAStateThatCouldNotBeTheAgents`,
    `GuestHostCallTests.refusesWireValuesOutOfShape`, `GuestKeyboardLayoutTests.dropsEntriesItCannotUse`,
    `GuestTextTests.cutsBetweenCharactersAndOutsideEscapes`, `GuestRequestTests.checksProcessIdsWaitsAndChunks`,
    `GuestTunnelFramesTests.idsAreSixteenHexDigits`, `WindowsScreenTests.findsNothingWithoutAStopCodeLine`,
    `WorkspaceStreamTests.refusesAFileWithoutADigestOrACutBody`,
    `GuestAgentClientTests.aDigestInFullwidthDigitsClosesTheConnection` and
    `DeviceIdentifiersTests.serialPortTakesATestsIDs` refuse fullwidth digits; `guest-data`'s seed `fullwidth-escapes`,
    on which the old oracle traps.
  - Point 9's note of 2026-11-03 (FX-125): `ASCIIHexTests`, `IPv4AddressTests.rejectsMalformedText`,
    `MACAddressTests.rejectsMalformedText`, `NetworkSpecTests.refusesASubnetWithoutDigitsAfterItsSlash`,
    `PortForwardTests.parsesKeys` and `refusesPortsOutOfRangeAndMalformedText`,
    `MacAccessibilityPaneTests.noVersionNamesNoPane`, `AuditChainTests.readsSeqsOfNamesAndHeadsAsDigitsOnly`,
    `WindowsKeyboardsTests.refusesMalformedLists`, `WindowsScreenTests.findsNothingWithoutAStopCodeLine`,
    `DeviceIdentifiersTests.serialPortTakesATestsIDs`,
    `YAMLDocumentTests.takesHexDigitsAloneInAnEscapeAndOneSignBeforeANumber`,
    `TOMLDocumentTests.readsAnEscapeOnlyFromHexDigits`, `VMXFileTests.takesNoSignInANumberAnEscapeOrADevice`,
    `VMDKDescriptorTests.takesNoSignInAnIDOrANumber`, `ExpandingImageTests.takesNoSignInANumber`,
    `TarReaderTests.readsOctalDigitsAloneInANumberField`, `DebianArchiveTests.readsAMemberSizeOfDigitsAlone`,
    `ImageDownloadTests.readsA416sCompleteLengthAsDigitsAlone`, `VirtualMachineToolboxTests.refusesAModeThatIsNotOctal`,
    `AgentCommandLineTests.theCommandLineRefusesWhatNoToolTakes`, `FileReportOutboxTests.takesNoSignInANamesTime`,
    `URLSessionReportTransportTests.mapsEveryStatus` and `GuestAgentClientTests.cutsWhatGuestInfoNames`; the seeds
    `info-signed-addresses`, `signed-numbers`, `chain-xml-signed`, `vmx-signed-numbers` and `signed-checksum`. Against
    the parsers before the note, 19 of these 23 parser tests fail; the stop code's, the USB IDs', the LCID's and
    `PortForward(parsing:)`'s refused a sign already. `make fuzz FUZZ_SECONDS=60` on `agent-replies`, `vmdk`,
    `expanding-disk`, `machine-bundle`, `tar` and `mcp-messages` found nothing.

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
     it in an autorelease pool of its own; a watchdog aborts an input past its limit, in the child and in a replay. A
     failed check is a `fatalError` naming the property. When the child fails, the parent records the input and the
     end of the standard error as attachments, the input as base64 in the issue when it is at most 4 KiB, a copy under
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
   5,000 and 5,000 for `qcow2`, `tar` and `xz`, as `UnpackerFuzzTests` ran. Its time limits are watchdogs: 5 seconds
   an input. `cargo test` replays the agent's corpus on the pinned stable, each input under 10 seconds. `make fuzz`
   runs each target `FUZZ_SECONDS`, 60 by default, at most 10 seconds an input, with a seed it prints or
   `OSMATES_FUZZ_SEED`; `FUZZ_TARGETS` picks targets, each of which needs its corpus folder, and `FUZZ_JOBS` how many
   run at once. An allocation over 512 MiB, twice the largest a device makes by design, is a finding.
6. **Corpus.** `Packages/OSMatesKit/Fuzz/<target>/` holds `seed-*` files, which `OSMATES_FUZZ_WRITE_SEEDS=1` writes
   from each target's seeds and writes again when an encoding changes, and `crash-<12 hex digits of SHA-256>` files of
   fixed findings, which are only added. Git treats them as binary.
7. **Targets.** By boundary, with the part that adds each:
   - Guest to the worker's device models: `virtqueue`, `xhci` (registers, command ring, device context base array,
     contexts, transfer rings, event ring segments, with the machine's USB devices), `usb-hid`, `usb-serial`,
     `usb-storage` (Bulk-Only and SCSI), `nvme-prp` (PRP lists, DSM ranges), `nvme-commands` (part 1); `virtio-pci`,
     `virtio-net` (frames from the network too), `virtio-gpu`, `virtio-fs`, `mmio` (PL011, PL031, flash, generic event
     device, power supply, the TPM's physical presence region, PCI host), `fw-cfg` (with ramfb's configuration and the
     generation counter's address), `tpm-fifo`, `tpm-commands` (libtpms as OSMates links it), `console-faults`
     (part 2).
   - Guest agent to the host: `agent-frames`, `agent-replies` (every reply and its bytes, through a scripted agent),
     `workspace-stream` (and the patch made from it), `ssh-host-key` (part 2).
   - The guest's files and disks on the Mac: `gpt` (part 2).
   - Downloaded images and signatures, and images handed over: `qcow2`, `tar`, `xz`, `openpgp`, `image-checksums`
     (checksum lists, and the digests the person or an MCP client gives) (part 3); `efi-boot-check` came with
     ADR-0117 and in part 3 takes the unpacker's FAT16 and FAT32 disks. Debian's `InRelease` and `Packages` are read
     only after their signature or digest, so they have none.
   - MCP clients: `mcp-messages`, `user-data`. Other local programs: `app-links` (`osmates://`, the update's link
     among them) (part 3).
   - Recordings and diagnostics: `cast-writer` (a program's output into a cast), `recording-index` (the index as the
     app and the command line read it), `diagnostics-text` (a console's newest lines, image markers and redaction)
     (part 3).
   - Inside the guest, in the agent: `agent_frame`, `agent_helper_wire`, `agent_gitignore`, `agent_dib`,
     `agent_host_request` (part 3).
8. **Guest agent.** In part 3 the crate gets a library with `protocol`, `gitignore`, `helper_wire`,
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
9. **Findings.** A finding is fixed in the part that finds it, with its input as a `crash-*` file and a unit test when
   the guest sees the change. The device answers as it already answers the nearest case, else as hardware or QEMU does:
   an address that wraps past 2^64 is outside guest RAM, so a transfer gets TRB Error, as one whose buffer is outside
   RAM does in either direction, an output context gets Parameter Error and an event ring segment is refused as one of a
   bad size is; a doorbell, a port's resume or wake, and a scheduled check each fetch at most 2^16 TRBs, Link TRBs among
   them, and Stop Endpoint's walk counts against its run of the command ring; a control transfer gives its device at
   most its wLength, as QEMU's do; the DVD drive stalls an IN transfer too short for its CSW; in part 2 fw_cfg
   zero-fills past an item in guest memory, refuses a write that does not fit before reading guest memory and moves
   its offset only through the item, as QEMU does; a GPU resource's sides are bounded before their product, as a
   restore bounds them; and a restore takes every state the guest's writes can leave, such as features a driver wrote
   that FEATURES_OK refused and offloads it kept after it cleared FEATURES_OK, but for a receive buffer virtio-net holds
   whose descriptors the guest changed since, which the restore walks again and refuses, at the cost of that guest's
   own saved state. A finding that takes more than a day becomes an FX item.

   In part 3 the agent's wildmatch stops a star's retries on git's aborts, as wildmatch.c does; a digest is ASCII
   hex; an index line naming a file no recording makes is left out of the export and the trajectory; a console's
   newest lines start at a whole character; `osmates mcp` refuses a request whose id is still running, or cancelled and
   not yet ended, as MCP forbids reusing one; and the next `osmatesd` closes a recording left open through the cast and
   video names it gives and plain files only.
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
  Part 2's 14 targets add little: on 2026-10-29 the second run took 37 seconds, and 39 with part 1's targets alone on
  the same build, as their children run four at a time beside `UnpackerFuzzTests`, which take the longest. While a
  group run's guest loaded the Mac, `UnpackerFuzzTests` once passed their 3-minute limits there.
- `make fuzz` downloads libfuzzer-sys' crate and builds libFuzzer on first use, builds the package again with
  AddressSanitizer and coverage, and from part 3 installs the pinned nightly through rustup and cargo-fuzz into
  `.build`.
- AddressSanitizer covers OSMates' Swift and the agent's Rust, not libtpms and libcrypto, which come prebuilt;
  libtpms is fuzzed upstream in OSS-Fuzz.
- The worker without App Sandbox stays the main residual risk, which the threat model says, with files from a guest
  that carry no quarantine (SF-13) and the root agent on paths unprivileged guest users can write.
- From part 3 the agent's executable reaches its parsers through the library, and its behaviour changes only where the
  amendment of ADR-0082 point 8 says.
- Part 3's targets add 3 to 7 seconds to `make test`'s second run (probe make-test-budget): on 2026-11-02, on one build
  at a load of 6 to 11, it took 34, 38 and 35 seconds with every Swift target, and 31, 30 and 31 with main's targets
  and the unpacker's three, so `openpgp`, `mcp-messages` and `efi-boot-check` keep 400 mutations. Alone, past the 5
  seconds a run takes to start, `mcp-messages` took 7 seconds, `qcow2` 6 and the others about 1.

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
