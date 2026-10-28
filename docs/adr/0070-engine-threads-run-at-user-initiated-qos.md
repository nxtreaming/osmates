# ADR-0070: The engine's vCPU, disk, serial and network threads, and a worker's requests, run at user-initiated QoS

- Status: accepted. Amends point 3 of [ADR-0018](0018-hypervisor-engine.md): the vCPU threads run at user-initiated
  QoS. Amends points 4 and 11 of [ADR-0046](0046-hypervisor-disk-io.md) and its consequence on the vCPU threads' QoS:
  its NVMe I/O threads run at user-initiated QoS too, point 11's Windows measurement reads once more with the Mac
  busy, and the vCPU threads no longer run at the default QoS. The same holds for the vCPUs' QoS in
  [ADR-0062](0062-share-reads-that-viofs-fails.md). Keeps the App Nap activity of point 8 of
  [ADR-0053](0053-disk-image-copies-take-the-clone-work.md). The QoS part of roadmap WE-17; its processor tables,
  cache structures, debug port table and MPIDR groups, and WE-15's activity meter, are
  [ADR-0076](0076-processors-caches-and-activity.md), which amends point 1: the machine's own queue runs at
  user-initiated QoS too, as the activity meter's timer runs on it.
  Point 1 is amended by [ADR-0099](0099-engine-machines-play-and-record-through-a-usb-audio-device.md): the xHCI's
  isochronous thread runs at user-initiated QoS too
  (`IsochronousSchedulerTests.startsOnTheFirstWakeAtUserInitiatedQoS`).
- Date: 2026-10-22
- Evidence: `BlockIOThreadsTests.runsDiskWorkAtUserInitiatedQoS`, `VirtioNetTests.receivesAtUserInitiatedQoS`,
  `USBSerialPortTests.pumpsAtUserInitiatedQoS`, each failing without this decision;
  `IntegrationTests.HypervisorEngine.runsItsVCPUsAtUserInitiatedQoS`; the Windows step `disk` with its loaded run.
  Measured on clones of the Windows suite's base under main's build and this one, in Consequences.

## Context

The engine's own threads were Foundation threads without a QoS: one per vCPU, the reset thread, 32 NVMe I/O threads
per disk and the USB serial port's two pumps, which carry the guest agent's channel. Such a thread starts at the
default QoS. The PL011 console writes on the vCPU thread that stores to it. The engine's queues, but for the snapshot
hold's (user-initiated since [ADR-0053](0053-disk-image-copies-take-the-clone-work.md)), have no QoS of their own,
and a block runs at the QoS of the thread that submitted it; vmnet calls the interface's queue from threads of
its own, so the virtio-net receive pass it schedules ran at the default QoS whatever the vCPUs ran at.

A request of `osmates` reaches the worker through `osmatesd` over XPC, and the worker's `DaemonConnection` answered it
in a task at the QoS of XPC's handler, the default. The guest agent channel reads through Foundation's readability
handler, which runs at the default QoS whatever the QoS of the thread that set it.

Measured on the development Mac (M4 Pro, 8 performance and 4 efficiency cores, macOS 27.0.1) in an app with no Dock
icon, launched through Launch Services without activation as `osmatesd` launches a worker: busy threads at utility,
default, user-initiated and user-interactive QoS ran at priority 20, 31, 37 and 46, steady while they spun, and the
main thread at 46. A program started from a shell ran a user-initiated thread at 31. A worker running an engine
machine had its vCPU threads at 31.

Apple's guidance for Apple silicon is QoS: the system uses it to decide which work runs, and where. No API puts a
thread on a kind of core, and `thread_policy_set` and `setpriority` are what QoS replaced. The SDK keeps
user-interactive for "critical interaction with the user such as handling events on the main event loop, view
drawing, animation", and user-initiated for work the person is waiting for.

At the default QoS the guest shared the Mac with every build and script on it. With other projects' builds holding
the load average at 60 to 90, Windows read 4 KiB at random at 14,000 to 31,000 IOPS against 67,000 to 86,000 on a
quiet host ([ADR-0046](0046-hypervisor-disk-io.md)). A worker whose window is hidden holds a user-initiated,
latency-critical activity, without which App Nap had its threads at priority 4
([ADR-0053](0053-disk-image-copies-take-the-clone-work.md)); with it they stayed at 31.

## Decision

1. **User-initiated.** These start at user-initiated QoS:
   - the vCPU threads and the reset thread;
   - each disk's NVMe I/O threads;
   - the USB serial port's two pumps;
   - virtio-net's receive queue and the vmnet interface's queue, on which vmnet says frames arrived.

   The engine's other queues (NVMe admin, interrupts, notices and shutdowns, the sync group, GPU, network transmit,
   file system, TPM, xHCI wakeups, the clock) take their work from these threads and run it at their QoS. The snapshot
   hold's queue is user-initiated already, and the shares' queue takes its work from the runner. The machine's own
   queue stays as it is: nothing the guest waits for runs on it.
2. **Requests.** A worker answers `osmatesd`'s requests for its machine in tasks at user-initiated QoS. With only the
   vCPU threads at user-initiated, a guest spinning on as many vCPUs as the Mac has processors made `vm exec` and
   `vm screenshot` take 2.7 to 3.5 times as long as on an idle guest; with the requests too, `vm exec` took 1.2 times
   as long and `vm screenshot` about as long as with main's build. `osmates` and `osmatesd` keep their QoS, and the
   agent channel's reads stay at the default.
3. **Every machine.** An engine machine runs at user-initiated QoS whether or not its window shows: most agents'
   machines have none, and the person waits for what they were handed. The owner reviews this with the cost to the
   Mac's own work in the consequences.
4. **App Nap.** The worker's activity of [ADR-0053](0053-disk-image-copies-take-the-clone-work.md) stays, so a hidden
   worker keeps these priorities.
5. **Measured in the suites.** `IntegrationTests.HypervisorEngine.runsItsVCPUsAtUserInitiatedQoS` has Ubuntu spin on
   its 4 vCPUs and finds at least 4 busy threads of the worker at priority 37 in `ps -M`. The Windows step `disk`
   reads 4 KiB at random once more while the test process keeps a busy thread at the default QoS on every processor
   of the Mac, and needs 70 percent of the quiet runs' best.

Rejected:

- User-interactive: a busy guest would be level with every app's main thread and event handling.
- The default QoS: the guest loses to builds, as WE-04 measured.
- User-initiated only while the machine's window is on screen: agents' machines have none, and would get WE-04's slow
  disk back.
- `thread_policy_set` or `setpriority`: Apple points to QoS instead.
- Requests at the default QoS: a guest that fills the Mac holds up every agent's `vm exec` and `vm screenshot`.
- The agent channel's reads on a user-initiated queue of their own: the requests' QoS alone brought the round trips
  back.

## Consequences

- A busy guest goes before the Mac's default-QoS work and work started from a terminal, and shares the cores with
  user-initiated work such as an IDE's builds; the Mac's interface goes first. A guest that spins takes up to one core
  per vCPU from the rest of the Mac.
- Beside other work at the default QoS, the guest keeps its disk and most of its processors: Windows read at random
  at 98 to 108 percent of its quiet rate with every processor of the Mac busy, against 13 to 23 percent before.
- The Mac's default-QoS work pays. A job that filled every processor ran 1.9 times as long while the guest spun on 4
  vCPUs, against 1.0 to 1.4 times before, when the guest gave way. Beside a guest spinning on 12 vCPUs, as many as the
  Mac has processors, it ran 7 to 18 times as long, against as long as alone before: such a guest leaves the Mac's
  default-QoS work and terminal work little but what the scheduler keeps for a lower QoS.
- The guest still runs where macOS puts it: a machine with more vCPUs than the Mac has performance cores runs some on
  efficiency cores.
- Machines on Virtualization.framework run in the framework's process, at its QoS, as before. Their workers answer
  requests at user-initiated QoS too.

### Measurements

On 2026-10-22 on the development Mac, Debug builds, clones of the Windows suite's base ran under main's build and
this one in turn:

- 4 vCPUs, load averages of 4 to 19, this build before decision 2. With the guest spinning on every vCPU, `ps -M`
  showed the worker's 4 busy threads at priority 31 with main's build and 37 with this one, as
  `runsItsVCPUsAtUserInitiatedQoS` did on Ubuntu, which fails with main's. fio's 4 KiB random reads at a depth of 32
  beside 12 busy default-QoS threads on the Mac, from a shell or from the test process, kept 11,000 to 14,300 IOPS of
  53,000 to 82,600 quiet with main's build, and 77,400 to 81,500 of 75,400 to 78,600 with this one; the `disk` step
  failed its 70 percent with main's build (11,199 of 82,625) and passed with this one (77,443 of 78,587). PowerShell
  hashing 32 MiB 400 times on each vCPU took 15 to 20 percent longer beside the busy threads with main's build and 4
  to 10 with this one, in three paired runs of each; an earlier pair of each took 23 percent with main's build and 41
  with this one, whose quiet run took 7.72 seconds against 5.4 to 5.6 in every other. A fixed job of 12 default-QoS
  threads on the Mac, 6.6 to 7.3 seconds alone, took 6.4 to 9.5 beside the spinning guest with main's build and 12.5
  to 13.0 with this one.
- 4 and then 12 vCPUs, Windows spinning at idle priority so that the agent's work in the guest goes first, two runs
  of each build and of a build with only the vCPU threads at user-initiated, load averages of 5 to 50 from the runs
  themselves. With 12 vCPUs spinning, `ps -M` showed 12 busy threads at 31 with main's build and 37 with the others,
  and the 12-thread job took 6.9 to 8.2 seconds with main's build, as alone, and 57 to 121 with the others, against
  6.1 to 8.6 alone (13.7 once). The p50 of 20 round trips of `vm exec` (cmd's `echo`) and `vm screenshot`, in
  milliseconds:

  | Guest | main | vCPU threads only | this build |
  | --- | --- | --- | --- |
  | idle | 41 to 43, 178 to 275 | 43 to 65, 155 to 214 | 69 to 72, 193 |
  | 4 vCPUs spinning, 12 busy Mac threads | 87 to 111, 210 to 380 | 78 to 85, 234 to 262 | 70 to 71, 182 to 193 |
  | 12 vCPUs spinning | 53 to 62, 166 to 169 | 151 to 175, 541 to 643 | 87, 189 |
  | 12 vCPUs spinning, 12 busy Mac threads | 117 to 120, 205 to 218 | 121 to 164, 483 to 708 | 84, 192 |

  The idle screenshot of this build is the second run's: the first read 38 to 76, which no other run came near.

  In the second run of this build, other builds on the Mac held the load average at 57 to 150 once the guest had 12
  vCPUs: `vm exec` took 138 to 146 and `vm screenshot` 182 with them spinning, and the 12-thread job 167 to 172
  seconds beside them against 18 to 20 alone.
