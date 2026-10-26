import OSMatesDomain
import Testing

// Linux's own strings, in the formats kernel/panic.c, arch/arm64, mm, lib/bug.c, block/blk-mq.c, fs/buffer.c,
// fs/ext4/super.c and fs/btrfs/messages.c print them (ADR-0073).
@Suite struct GuestKernelFaultTests {
    func fault(_ line: String) -> GuestKernelFault? {
        let faults = GuestKernelFault.faults(in: line)
        #expect(faults.count <= 1)
        return faults.first
    }

    @Test func findsAPanicAndItsEnd() {
        #expect(
            fault("[  132.212345] Kernel panic - not syncing: sysrq triggered crash")
                == GuestKernelFault(kind: .panic, message: "sysrq triggered crash"))
        #expect(
            fault("[  132.912345] ---[ end Kernel panic - not syncing: sysrq triggered crash ]---")
                == GuestKernelFault(kind: .panicHalted, message: "sysrq triggered crash"))
        #expect(
            fault("[    1.000000][    T1] Kernel panic - not syncing: x")
                == GuestKernelFault(kind: .panic, message: "x"), "with a caller id")
        #expect(
            fault("Kernel panic - not syncing: VFS: Unable to mount root fs")?.kind == .panic, "without a timestamp")
    }

    // systemd's status line goes before the kernel's timestamp on the engine's console.
    @Test func findsAPanicAfterSystemdsStatus() {
        let line =
            "\r\u{1B}[K[**    ] (1 of 6) Job dev-ttyAMA0.device/start running (1min 37s / 1min 34s)"
            + "[  132.212345] Kernel panic - not syncing: sysrq triggered crash\r\n"
        #expect(GuestKernelFault.faults(in: line) == [GuestKernelFault(kind: .panic, message: "sysrq triggered crash")])
    }

    @Test func findsOopses() {
        for line in [
            "[   10.000001] Internal error: Oops: 0000000096000004 [#1] SMP",
            "[   10.000001] Unable to handle kernel paging request at virtual address dead000000000108",
            "[   10.000001] kernel BUG at mm/slub.c:430!",
            "[   10.000001] BUG: Bad page state in process kswapd0  pfn:4a2f1",
            "[   10.000001] BUG: Bad page map in process bash  pte:000000004a2f1f43 pmd:00000000",
        ] {
            #expect(fault(line)?.kind == .oops, "\(line)")
            #expect(fault(line)?.message == String(line.dropFirst(15)))
        }
    }

    @Test func findsDiskErrors() {
        for line in [
            "[   20.5] I/O error, dev vda, sector 2048 op 0x1:(WRITE) flags 0x800 phys_seg 1 prio class 0",
            "[   20.5] critical medium error, dev vda, sector 8 op 0x0:(READ) flags 0x0",
            "[   20.5] Buffer I/O error on dev vda1, logical block 0, lost async page write",
            "[   20.5] EXT4-fs error (device vda1): ext4_journal_check_start:84: comm kworker: Detected aborted journal",
            "[   20.5] EXT4-fs (vda1): Remounting filesystem read-only",
            "[   20.5] BTRFS error (device vda3): bdev /dev/vda3 errs: wr 1, rd 0, flush 0, corrupt 0, gen 0",
            "[   20.5] BTRFS critical (device vda3): corrupt leaf: root=2 block=30588928 slot=10",
            "[   20.5] BTRFS: error (device vda3) in btrfs_commit_transaction:2500: errno=-28 No space left",
        ] {
            #expect(fault(line)?.kind == .storage, "\(line)")
        }
    }

    // A path or a task name of 15 characters cannot make one.
    @Test func refusesForgedLines() {
        for line in [
            "[   30.0] process '/tmp/Kernel panic - not syncing: x' started with executable stack",
            "[   30.0] Internal error:[1234]: unhandled exception: EL0 Instruction Abort in user mode",
            "[   30.0] kernel BUG at [1234]: unhandled exception: EL0 Instruction Abort in user mode",
            "[   30.0] I/O error, dev [1234]: unhandled exception: EL0 Instruction Abort in user mode",
            "[   30.0] EXT4-fs (vda1):[1234]: unhandled exception: EL0 Instruction Abort in user mode",
            "[   30.0] audit: comm [   31.0] Kernel panic - not syncing: forged",
            "[   30.0] something said Kernel panic - not syncing: forged",
            "Unable to handle kernel[1234]: unhandled exception",
        ] {
            #expect(fault(line) == nil, "\(line)")
        }
    }

    // A busy host causes these.
    @Test func ignoresLockupsAndStalls() {
        for line in [
            "[   40.0] watchdog: BUG: soft lockup - CPU#0 stuck for 26s! [systemd-udevd:250]",
            "[  109.266748] watchdog: Watchdog detected hard LOCKUP on cpu 0",
            "[   41.0] rcu: INFO: rcu_sched detected stalls on CPUs/tasks:",
            "[   41.0] rcu: INFO: rcu_preempt self-detected stall on CPU",
        ] {
            #expect(fault(line) == nil, "\(line)")
        }
    }

    @Test func keepsTheMessagePrintableAndShort() {
        let line =
            "[ 1.5] Kernel panic - not syncing: \u{07}bell\u{1B}[31mred\u{1B}[0m é" + String(repeating: "x", count: 400)
        let message = fault(line)?.message
        #expect(message?.hasPrefix("bellred ") == true)
        #expect(message?.count == GuestKernelFault.messageLimit)
        #expect(message?.unicodeScalars.allSatisfy { (0x20...0x7E).contains($0.value) } == true)
    }

    @Test func describesItself() {
        #expect(
            GuestKernelFault(kind: .panic, message: "sysrq triggered crash").description
                == "the guest's kernel panicked: sysrq triggered crash")
        #expect(GuestKernelFault(kind: .oops, message: "x").description == "the guest's kernel reported: x")
        #expect(GuestKernelFault(kind: .storage, message: "x").description == "the guest saw a disk error: x")
    }

    @Test func watchesOneOfAKindEveryTenSeconds() {
        let start = ContinuousClock.now
        var watch = GuestKernelFault.Watch()
        let oops = GuestKernelFault(kind: .oops, message: "x")
        let disk = GuestKernelFault(kind: .storage, message: "y")
        #expect(watch.take(oops, at: start) == oops)
        #expect(watch.take(oops, at: start + .seconds(5)) == nil)
        #expect(watch.take(disk, at: start + .seconds(5)) == disk, "another kind")
        #expect(watch.take(oops, at: start + .seconds(11)) == oops)
    }

    @Test func watchesOnePanicAndOneEndARun() {
        let start = ContinuousClock.now
        var watch = GuestKernelFault.Watch()
        let panic = GuestKernelFault(kind: .panic, message: "a")
        let end = GuestKernelFault(kind: .panicHalted, message: "a")
        #expect(watch.take(panic, at: start) == panic)
        #expect(watch.take(end, at: start + .seconds(1)) == end)
        #expect(watch.take(panic, at: start + .seconds(60)) == nil)
        #expect(watch.take(end, at: start + .seconds(60)) == nil)
        watch.guestRestarted()
        #expect(watch.take(panic, at: start + .seconds(120)) == panic, "the engine's guest restarted")
        #expect(watch.take(line: "[ 5.0] Kernel panic - not syncing: b", at: start + .seconds(121)).isEmpty)
    }
}
