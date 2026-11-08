# Memory and saved-state probes

What [ADR-0064](../../../docs/adr/0064-hypervisor-memory-and-suspend.md) measured before it was decided. Its context has the
results. They are evidence, not product code, and are kept as they were run.

| Probe | Checks |
|---|---|
| `memory-throughput.swift` | 8 GiB written in 64 MiB stripes with `F_NOCACHE` and `F_FULLFSYNC` on 1, 4 and 8 threads, and read back into new memory; then a sparse memory, its zero pages left out at 16 KiB and at 1 MiB, with what APFS keeps as holes before and after they are punched |
| `OSMatesStateProbe` (`Packages/OSMatesKit/Sources/OSMatesStateProbe`) | The registers Hypervisor.framework reads and writes, the ID registers it takes back, the vtimer offset a vCPU starts with, both ways of restoring the GIC, and `CNTPCT_EL0` against `mach_absolute_time` in two processes; `IntegrationTests.HypervisorEngine.restoresEveryRegisterAndTheGIC` runs it |
| A Windows clone | On a clone of the Windows suite's base: which INF names `VM_Gen_Counter`, searched with PowerShell's `Select-String` over `C:\Windows\INF` and the driver store; and each vCPU's `CNTV_CTL_EL0`, `CNTP_CTL_EL0` and `CNTP_CVAL_EL0` as it powered off, at the restart of the clone's first start and at its shutdown, and at its thread's end, from log lines added to `VirtualCPU` for the run and not kept. The log's count at WFIs has nothing: with the GIC, the engine handles no WFI |

```sh
swiftc -O -o memory-throughput memory-throughput.swift
./memory-throughput <folder on the volume to measure> 8
```

It needs about 8 GiB of free memory and as much free space, and deletes its files. The state probe is built and
signed by `make .build/state-probe/osmates-state-probe`; run `save <folder>`, then `restore <folder> data` and
`restore <folder> registers`.
