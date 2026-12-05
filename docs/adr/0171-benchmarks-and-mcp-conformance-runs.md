---
status: accepted
date: 2026-11-10
---

# ADR-0171: Benchmarks measure one guest at a time with `make benchmark`, and `osmates mcp` is checked with the MCP SDK's client

## Context

- Published numbers for Windows, macOS and Linux need the raw data, the commands that made it, the Mac and the build,
  and someone else has to be able to run them again.
- The integration suites already measure parts (the Windows suite's fio step, ADR-0046; `NetworkStart` timings), but
  as pass or fail checks against thresholds, not as data.
- Tests run one guest at a time (ADR-0055 point 11).
- The Model Context Protocol has an official conformance suite, `@modelcontextprotocol/conformance` (0.1.16 stable,
  0.2.0-alpha.12 on 2026-10-01). Its `server` command takes only a Streamable HTTP URL and sends no headers, and most
  of its server scenarios call the reference test server's tools (`test_simple_text` and others).
- `osmates mcp` speaks stdio. `osmates-remoted`'s HTTP listener answers 401 to a request without a bearer token
  (ADR-0150 point 7), and its tools are the stdio server's, with none added.
- The official TypeScript SDK's client, `@modelcontextprotocol/client` 2.x, speaks 2026-07-28 and the 2025 handshake. It
  checks every result against the specification's schemas and a tool's structured output against its output schema,
  with Ajv for JSON Schema 2020-12.

## Decision

1. **Benchmark.** `scripts/test/benchmark.py` measures one stopped machine at a time and refuses while any machine
   runs. It clones the machine with an open network and itself as the clone's owner, and deletes the clone at its end,
   after a failure too. Metrics:
   - `boot-to-agent`: `vm start --wait agent --no-window` of the clone, 5 times.
   - fio 3 times each, after one read that lays the file out: 1 MiB reads and writes at queue depth 8, and 4 KiB random
     reads and writes in 4 jobs at queue depth 8, 10 seconds after 3 of ramp, direct I/O on a 4 GiB file. The engine
     is the system's own: libaio on Linux, posixaio on macOS, windowsaio with threads on Windows.
   - `iperf3-guest-to-host`: the guest's iperf3 client sends to an iperf3 server on the Mac at the guest's default
     gateway for 10 seconds after 2 omitted, 3 times; the value is the receiver's. The server listens on that address
     alone, and a gateway that is no address of the Mac leaves the metric without a value.
   - `screenshot`: `vm screenshot`, 20 times.
   - `snapshot`, `snapshot-with-memory` and `revert-to-memory`, 5 times.
   - `run-first-command`: `osmates run <machine> -- <true>` from start to exit, 20 times.
2. **Data.** `samples.csv` has a row a sample: run, machine, system, guest, metric, unit, sample, value, the command
   as typed with `osmates`, the Mac (model, chip, memory), its macOS version and build, the OSMates version, build
   number, configuration and commit, and a note. A metric that can't be measured gets a row without a value, with the
   reason in the note. `summary.csv` gives p50 and p95 a metric, linear between the closest ranks, with the sample
   count, the extremes and the first command.
3. **Tools.** Linux guests install fio and iperf3 from their distribution. fio 3.43 and iperf3 3.22 for macOS are built
   from their checked release tarballs with macOS's own libraries; the Mac's iperf3 server is that build. Windows uses
   fio's 3.43 installer, as the Windows suite does. ESnet ships no Windows build of iperf3, so a Windows run measures it
   only with an `iperf3.exe` someone puts in `.cache/test-tools/bench/windows-iperf3`.
4. **`make benchmark`.** It takes the integration lock, builds Release, registers that build's `osmatesd` for the run
   and unregisters it after, as `make uitest` does, and writes into `.build/benchmark/<run>`.
5. **MCP conformance.** `make mcp-conformance` runs `@modelcontextprotocol/client` 2.4.0, its tree pinned with npm's
   integrity hashes in `scripts/test/mcp-conformance/package-lock.json`, against `osmates mcp serve` pinned to 2026-07-28
   and then through the 2025 handshake at 2025-11-25: connect, the server's name and instructions, `ping` (2025),
   `tools/list`, each tool's input and output schema compiled with the SDK's validator, the resource lists, and
   `vm_list`. With `CONFORMANCE_MACHINE` it allows node to observe a running clone for the run and adds `vm_info`,
   `vm_snapshots`, `vm_events`, `screen_capture` and the `info` resource. The official conformance suite waits for a
   server mode that reaches stdio or sends a header.
6. **Runs before a release.** `make benchmark` runs once per system and `make mcp-conformance` with a clone, one guest
   at a time, and the CSV files and the results file are kept.

## Consequences

- Each number comes with its raw samples and the command that made it; `benchmark.py summary` joins the runs of each
  system into one table for a page.
- A Debug build's numbers are not the published ones: `make benchmark` builds Release.
- A run takes about an hour on Linux and longer on Windows, mostly the 20 runs and 5 boots.
- The Mac's firewall can hold iperf3's server: allow it, or the iperf3 rows fail.
- MCP checks cover what the SDK enforces and the tools that read a machine, not the HTTP transport.

## Alternatives

- The official conformance suite against the HTTP listener through a proxy that adds the token: the proxy would be
  what is tested for Host, Origin and streaming, and the suite's tool scenarios would still fail on fixtures OSMates
  must not add.
- A Swift integration test like the soak: the data and commands would live in test code, and a page could not show a
  command a reader can run.
- iperf3 from Homebrew on the Mac: it would tie the run to the person's Homebrew, and a macOS guest has none.

## Amendments

- 2026-11-11, what the site publishes. `run-first-command` is now the time from `osmates run` to the first output of the
  program (`/bin/echo osmates-bench`, on Windows `cmd.exe /c "echo osmates-bench"`), and `run-to-exit` the same run's
  exit. The disk jobs are the job file `scripts/test/benchmark.fio`, run one section at a time in the guest with the
  file and the engine set through the environment. The run waits 60 seconds after the last boot before fio. Each run's
  folder holds `samples.csv` (each sample with its time), `commands.txt`, `benchmark.fio`, `run.json` (the Mac's name,
  model, chip, cores and memory, the macOS version and build, the OSMates version, build, configuration and commit, the
  source machine's configuration without its MAC address or identifier, the `make` line, the counts and the tools'
  versions) and `summary.json`, in place of `summary.csv`. `benchmark.py summary <folder>...` joins one run per system
  into the JSON osmates.com/benchmarks reads, with each file's SHA-256; `--placeholder` writes the same shape with
  nothing measured.
- 2026-11-13, Metal in macOS guests. `scripts/test/metal-probe` builds `osmates-metal-probe`, a Swift program on public
  Metal API, with no shim in the guest. It prints JSON: the macOS version and build, the default `MTLDevice`'s name,
  the `MTLGPUFamily` Apple, Mac, Common and Metal cases it supports, its argument buffers tier, ray tracing, maximum
  buffer length, threadgroup memory, unified memory and recommended working set, and 20 timings, after 2 left out, of
  a compute kernel (2^35 float operations in fused multiply-adds over 2^20 threads) and a render pass (32 blended
  layers over a 2048 x 2048 RGBA8 target with a shading loop). Each timing runs from commit to completion, with the
  GPU's own span when the device gives one. The probe checks what the GPU computed and fails rather than time a wrong
  result. The group `metal`, on macOS machines only, runs it on the Mac before the clone starts, then copies it into
  the guest and runs it through `vm exec` as root after the settle; `metal-mac.json` and `metal-guest.json` keep both
  reports. The guest writes its report, so benchmark.py checks each field's type and range before it keeps or shows
  one. `summary.json` gains `metalBenchmarks` (each benchmark's label, unit, rate unit and method) and a `metal`
  section per run: null for Windows and Linux; for macOS a note, the two files with their SHA-256, and for the guest
  and the Mac the system, the device and each benchmark's sample count, work, p50, p95, extremes, the GPU's p50 and
  the rate at p50. `summary` refuses a macOS run whose report is missing or out of shape, or whose guest and Mac did
  different work. osmates.com/benchmarks ignores the section until its page shows it.
- 2026-11-13, failures and machines without a display. A group that fails keeps its samples and the run goes on
  to the next group; it ends failed with each failure in `run.json` and no `summary.json`, so one failure no longer costs the other
  groups' numbers. A machine without a display gets a `screenshot` row without a value, with the reason. With such a
  clone, `make mcp-conformance` skips `screen_capture` and lists it under `skipped` with the reason, neither passed nor
  failed. A release run of either uses a source machine with a display.
