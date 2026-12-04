import Foundation

// The firmware starts the first boot option without waiting for a key. ArmVirtQemu reads QEMU's boot menu item and
// etc/boot-menu-wait at every boot into its front page timeout and the Timeout variable (QemuBootOrderLib's
// GetFrontPageTimeoutFromQemu); with the item off it waits the Timeout variable's seconds, 5 on a new store. The item is
// on only so that the firmware reads the wait, as QEMU's `-boot menu=on,splash-time=0` (ADR-0227).
enum BootManagerWait {
    static let menuItem: UInt16 = 0x000E
    static let waitFile = "etc/boot-menu-wait"

    static let items: [UInt16: Data] = [menuItem: Data([1, 0])]
    // Milliseconds, little-endian; the firmware rounds up to whole seconds.
    static let files = [FirmwareConfiguration.File(name: waitFile, data: Data([0, 0]))]
}
