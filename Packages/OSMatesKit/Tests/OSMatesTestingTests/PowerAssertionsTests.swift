import OSMatesTesting
import Testing

// From lines in the form `pmset -g assertions` prints on this Mac.
struct PowerAssertionsTests {
    static let listing = """
        Assertion status system-wide:
           PreventUserIdleSystemSleep     1
        Listed by owning process:
           pid 94458(caffeinate): [0x000244470001950b] 00:01:08 PreventUserIdleSystemSleep named: "caffeinate command-line tool"
        \tDetails: caffeinate asserting for 300 secs
           pid 797(coreaudiod): [0x0000a6f0000193f0] 00:00:12 PreventUserIdleSleep named: "com.apple.audio.context2712.preventuseridlesleep"
        \tCreated for PID: 4242.
           pid 797(coreaudiod): [0x0000a6f0000193f1] 00:00:12 PreventUserIdleSleep named: "com.apple.audio.context2713.preventuseridlesleep"
        \tCreated for PID: 777.
           pid 4242(OSMatesWorker): [0x0000a6f0000193f2] 00:00:03 UserIsActive named: "input"
           pid 5151(OSMatesWorker): [0x0000a6f0000193f3] 00:00:03 PreventUserIdleSystemSleep named: "machine"
        Kernel Assertions: 0x104=USB,MAGICWAKE
           id=556  level=255 0x4=USB creat=26/10/26, 20:28 description=Created for PID: 4242.
        """

    @Test func findsCoreAudiosAssertionForTheWorker() {
        let found = PowerAssertions.idleSleep(in: Self.listing, for: 4242)
        #expect(found.count == 1)
        #expect(found.first?.contains("context2712") == true)
    }

    @Test func findsTheWorkersOwn() {
        #expect(PowerAssertions.idleSleep(in: Self.listing, for: 5151).count == 1)
    }

    @Test func leavesOutOtherProcesses() {
        #expect(PowerAssertions.idleSleep(in: Self.listing, for: 1234).isEmpty)
        #expect(PowerAssertions.idleSleep(in: Self.listing, for: 777).count == 1)
    }
}
