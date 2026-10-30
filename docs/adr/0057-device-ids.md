# ADR-0057: Every PCI function has OSMates' subsystem ID, and the agent finds its serial port by name

- Status: accepted. Amends [ADR-0020](0020-hypervisor-devices.md), point 4's subsystem NQN, point 7 and the last
  consequence; [ADR-0023](0023-optical-discs.md), point 6; [ADR-0028](0028-windows-guest-agent.md), points 1 and 3;
  the consequence of [ADR-0030](0030-virtio-gpu.md) on `0x1AF4` and `OSM`;
  [ADR-0040](0040-guest-agent-updates-itself.md), point 3: the bootstrap holds the serial port's product string, not
  its IDs; and [ADR-0055](0055-windows-suite-on-a-base-install.md), point 1: the `device-ids` step after `smbios`, 41
  steps in all. Part 2 of [ADR-0064](0064-hypervisor-memory-and-suspend.md) adds the VM generation counter's `_HID`,
  `OSMT0001`, unregistered, to the table.
  The `0x610F0000` row is amended by [ADR-0096](0096-a-machine-on-the-engine-keeps-the-processor-it-was-made-with.md):
  the machine's configuration holds the MIDR_EL1, and the engine sets it in every vCPU.
  The `1209:0004` row is amended by [ADR-0099](0099-engine-machines-play-and-record-through-a-usb-audio-device.md): the
  ID is the USB audio device's, `OSMates Audio`. The `1014:0001` row is amended by
  [ADR-0105](0105-the-engines-tpm-is-a-crb-except-for-windows.md): a CRB carries it in `TPM_CRB_INTF_ID`.
  The `1209:0006` row is added by
  [ADR-0113](0113-engine-wheels-turn-by-parts-of-a-notch-and-capture-pointer-holds-a-relative-mouse.md): the relative
  mouse of Capture Pointer, from pid.codes' test range like the others, unregistered.
- Date: 2026-10-17
- Evidence: `DeviceIdentifiersTests`, `NVMeTests.becomesReadyAndIdentifiesItself`, `XHCITests`, `VirtioGPUTests`,
  `VirtioNetTests.answersAtTheDeviceNumbersItWasGiven`, `ACPITablesTests`,
  `TPMCommandResponseBufferTests.describesACRBInterfaceForTPM2`, `GuestAgentChannelTests.keepsTheBootstrap`,
  `MachineIdentityTests.namesEachDisksSubsystemTheSameAtEveryStart`, `USBSerialPortTests`,
  `WindowsDriverTests.bindsThroughTheINFsCompatibleID`, `WindowsSuitePlanTests`; the agent's
  `finds_the_serial_port_by_its_product_string`, `takes_no_other_port`, `keeps_the_channels` and
  `keeps_the_bootstrap`; `IntegrationTests.HypervisorEngine.carriesItsOwnDeviceIDs`; `IntegrationTests.Windows`'s
  `device-ids` step. On 2026-10-17, on a new clone of `winbase-409f8a5`, a Windows 11 build 26300 install made before
  this change: Windows booted from its NVMe controller with the new subsystem and bound every device without a problem
  at the first start; the base's agent updated to this build's 11 s after the start, and that one found its port by
  name; `MI_00` and the composite device both reported `OSMates Serial Port` as their
  `DEVPKEY_Device_BusReportedDeviceDesc`; with `TestSerialPortIDs` giving the clone `1209:000f`, the agent answered
  13 s after the start on a port Windows had not seen; the `device-ids` step passed in 1 min 54 s. An earlier clone of
  the same base, before the serial port's association and interface had names, gave the names, letters and profile of
  the consequences. `carriesItsOwnDeviceIDs` passed on Ubuntu 26.04's 7.0.0-34 and Debian 13's 6.12.111 cloud kernel.
  The same day, an Ubuntu 26.04 and a Debian 13 machine on the engine, from spec files with those images, started to
  cloud-init's end on main's build, which has the old IDs, and then twice on this one: their consoles, PCI IDs,
  network links and addresses, mounts, `/dev/disk/by-id` links, NVMe subsystems and `journalctl -b -p err` at each
  start gave the Linux consequences.

## Context

A guest learns what a device is from IDs that registries, specifications or other projects hand out. The engine
borrowed its IDs until RL-07 ([ADR-0020](0020-hypervisor-devices.md)): QEMU's PCI device IDs, QEMU's subsystem
`1af4:1100` on virtio functions and none (`0000:0000`) on the others, and pid.codes' test IDs on USB.

On 2026-10-11 the owner decided that OSMates registers or applies for nothing: no USB product IDs from pid.codes or
Openmoko, no T10 vendor ID, no ACPI vendor ID. The IDs the code uses stay, each with its status written down. On
2026-10-15 Red Hat assigned OSMates a PCI subsystem ID: Gerd Hoffmann's patch "[PATCH 2/2] pci id: assign pci
subsystem id for osmates" on qemu-devel adds to QEMU's `docs/specs/pci-ids.rst`: "1af4:1101 PCI Subsystem ID for
OSMates (github.com/osmates), will be used for virtio devices and pci class devices (xhci, nvme)". The patch may
come again as v2; the ID stands.

What reads the IDs:

- Windows builds a PCI function's hardware IDs from vendor, device, subsystem and revision, such as
  `PCI\VEN_1AF4&DEV_1041&SUBSYS_11011AF4&REV_01`, and its compatible IDs from vendor and device without the
  subsystem, and from the class. The engine's xHCI and NVMe controllers bind Windows' inbox drivers by class,
  `PCI\CC_0C0330` and `PCI\CC_010802`. virtio-win's NetKVM, viogpudo and viofs list QEMU's `SUBSYS_11001AF4` in
  their hardware ID and the bare `PCI\VEN_1AF4&DEV_10xx` as their compatible ID. Microsoft's publishing rules count a
  subsystem vendor of `0000` as invalid. A device instance's ID holds its hardware ID, so a function with another
  subsystem is a new device to an installed Windows.
- Linux keys its quirks on vendor and device, some on the subsystem too. In Debian 13's 6.12.111 and Ubuntu
  26.04's 7.0 (upstream `v6.12.111` and `v7.0`), none is keyed on `1af4:1100` or `0000:0000` for the drivers the
  engine's functions use:
  - `drivers/virtio/virtio_pci_common.c:669` (6.12.111), `:662` (7.0): `PCI_DEVICE(PCI_VENDOR_ID_REDHAT_QUMRANET,
    PCI_ANY_ID)`, any subsystem. `drivers/virtio/virtio_pci_modern_dev.c:247` and `:253` in both: the subsystem
    device counts only for a transitional device below `0x1040`, and the subsystem vendor becomes the virtio device's
    vendor, which stays `0x1AF4`.
  - `drivers/nvme/host/pci.c:3625` (6.12.111), `:4085` (7.0): `PCI_VDEVICE(REDHAT, 0x0010)` sets
    `NVME_QUIRK_BOGUS_NID` for any subsystem, so Linux still ignores the namespace's identifiers.
    `drivers/nvme/host/core.c:2794` (6.12.111), `:2988` (7.0): `core_quirks` has entries for VIDs `0x1179`, `0x14a4`,
    `0x1e0f` and `0x144d` only, which `quirk_matches` (`:2865`, `:3059`) compares with the Identify data's VID,
    model and firmware; the VID stays `0x1B36`. `core.c:2896` (6.12.111), `:3090` (7.0) builds an NQN from the
    Identify data's VID and SSVID only when SUBNQN is missing.
  - `drivers/usb/host/xhci-pci.c` and `xhci.c` have no entry for `1b36` or `1af4`; `xhci-pci.c:947` (6.12.111),
    `:946` (7.0) binds by class.
  - `drivers/pci/quirks.c` has one entry for `1b36`, `DECLARE_PCI_FIXUP_FINAL(PCI_VENDOR_ID_REDHAT, 0x0005, ...)`
    (`:6333` in 6.12.111, `:6349` in 7.0), for QEMU's PCI test device, which the engine does not have. It has none
    for `1b36:0008`, `000d` or `0010`, none for `1af4`, and its subsystem checks are all in fixups for other vendors'
    devices. On master of 2026-10-16 the users of `1af4:1100` (`PCI_SUBDEVICE_ID_QEMU`) are bochs, cirrus-qemu,
    ohci-pci, intel8x0 and i915's PCH check, for devices the engine does not have.
- The Windows agent found its serial port by `vid_1209&pid_0005` in the COM port interface's path, and ADR-0040
  froze those IDs as part of the bootstrap. Windows reports the string a USB device's bus gave it as the device's
  `DEVPKEY_Device_BusReportedDeviceDesc`, which `CM_Get_DevNode_PropertyW` and `SetupDiGetDeviceProperty` read.
  The COM port is the composite device's function, `USB\VID_1209&PID_0005&MI_00`, which usbccgp reports. Microsoft
  documents the IDs usbccgp gives a function but not which string it reports as the function's description: the
  association's iFunction, the first interface's iInterface or the device's iProduct. With neither of the first two
  named, as before this change, Windows 11 build 26300 reported the iProduct on `MI_00`: an observation, not a
  documented rule.
- NVMe 1.4 has Identify Controller report the VID and SSVID of the ID and SS registers, an IEEE OUI, and a
  subsystem NQN, which may take the UUID form `nqn.2014-08.org.nvmexpress:uuid:<uuid>` (7.9). IEEE lists OUI
  `00-00-00` as Xerox's.

## Decision

1. **One table.** The table below lists every ID a guest sees, and the model names and serial numbers guests build
   device IDs and names from: who gave each, whether OSMates has it registered or assigned, the specification that
   defines it and where the code has it. `DeviceIdentifiers` in `OSMatesHypervisor` holds the IDs that name a maker
   or a model; the devices take theirs from it. Free text, such as the model names, and IDs that a specification
   gives an interface stay with their devices. Of the registers Hypervisor.framework gives the vCPUs and the GIC, the
   table lists those that name a maker or a part. Nothing refuses an unregistered ID: the table says which are.
2. **PCI subsystem.** Every function, the host bridge included, has the subsystem `1af4:1101` that Red Hat assigned
   to OSMates, written by `PCIFunction` for every type 0 header. The device IDs stay: QEMU's `1b36:0008`, `000d` and
   `0010` for the host bridge, the xHCI and the NVMe controllers, a recorded deviation, and VIRTIO's `1af4:1040` plus
   the type for virtio devices, which VIRTIO 1.3 (4.1.2.1) requires; `0x1101` is at least the `0x40` it asks of a
   non-transitional device's subsystem ID.
3. **NVMe.** Identify Controller's VID and SSVID are the function's vendor and subsystem vendor, read from its
   configuration header: `0x1B36` and `0x1AF4`. The IEEE OUI stays 0, a recorded deviation: OSMates has no OUI.
   The subsystem NQN is `nqn.2014-08.org.nvmexpress:uuid:` and the lowercase version 5 UUID of
   `<IDENTIFIER>/disk/<index>/subsystem` ([ADR-0039](0039-hypervisor-smbios.md)), the same at every start and new for
   a clone.
4. **Serial port.** The Windows agent takes, among the present COM port interfaces, the one whose device's
   `DEVPKEY_Device_BusReportedDeviceDesc` is `OSMates Serial Port` exactly. It reads that property through CfgMgr32
   (`CM_Get_Device_Interface_PropertyW` for its instance ID, `CM_Locate_DevNodeW`, `CM_Get_DevNode_PropertyW`),
   which `serial.rs` already uses to list the COM ports, rather than SetupAPI's `SetupDiGetDeviceProperty`. No
   other port is taken, the first COM port neither. The string is the port's iProduct, `OSMates Serial Port`, and not
   the plan's `OSMates`, which is the iManufacturer of every OSMates USB device. The port's interface association
   (iFunction) and its communications interface (iInterface) name the same string, so `MI_00` reports it whichever
   of the three Windows takes. The string joins the bootstrap in place of the IDs: `bootstrap.json` has `channels`,
   the vsock port 1023 and the serial port's product, which the agent's tests, `GuestAgentChannelTests` and
   `DeviceIdentifiersTests` compare with both ends. The port's vendor and product IDs may change in a later build;
   its three strings may not.
5. **A test's IDs.** A Debug build's worker gives a machine's serial port the IDs its `TestSerialPortIDs` default
   holds for that machine's identifier, `vvvv:pppp` in hex, which a Release build never reads. The Windows suite's
   `device-ids` step sets `1209:000f` for its clone and deletes the default after; the suite deletes a leftover one
   before it starts, as a killed run can leave it.
6. **Existing machines.** A machine made before this change gets the new subsystem and NQN at its next start. There
   is no migration and no setting that keeps the old IDs.

### The IDs a guest sees

| ID | Where | Given by | Status for OSMates | Defined by | Code |
|---|---|---|---|---|---|
| `1af4:1101` | PCI subsystem of every function | Red Hat, 2026-10-15 | assigned | PCI Local Bus 3.0, 6.2.4; QEMU `docs/specs/pci-ids.rst` | `DeviceIdentifiers.pciSubsystem`, `PCIFunction` |
| `1b36:0008` | PCI host bridge, 00:00.0 | Red Hat's range for QEMU | not assigned, QEMU's: recorded deviation | QEMU `docs/specs/pci-ids.rst` | `DeviceIdentifiers.hostBridge`, `PCIHost` |
| `1b36:000d` | xHCI controller | Red Hat's range for QEMU | not assigned, QEMU's: recorded deviation | QEMU `docs/specs/pci-ids.rst` | `DeviceIdentifiers.xhci`, `XHCIController` |
| `1b36:0010` | NVMe controller, and Identify VID | Red Hat's range for QEMU | not assigned, QEMU's: recorded deviation; Linux applies `NVME_QUIRK_BOGUS_NID` | QEMU `docs/specs/pci-ids.rst`; NVMe 1.4, Identify Controller | `DeviceIdentifiers.nvme`, `NVMeController` |
| `0x1AF4` | NVMe Identify SSVID | Red Hat | the subsystem's vendor | NVMe 1.4, Identify Controller | `NVMeController`, from the header |
| `00-00-00` | NVMe Identify IEEE OUI | none | none: recorded deviation, IEEE lists it as Xerox's | NVMe 1.4, Identify Controller | `DeviceIdentifiers.nvmeIEEE` |
| `nqn.2014-08.org.nvmexpress:uuid:…` | NVMe subsystem NQN | NVM Express | needs no registration | NVMe 1.4, 7.9 | `NVMeController`, `MachineIdentity` |
| `1af4:1041`, `1050`, `105a` | virtio net, GPU and file system | VIRTIO | needs no registration | VIRTIO 1.3, 4.1.2.1 | `VirtioPCIFunction` |
| `1209:0001`, `0002`, `0003`, `0004`, `0005`, `0006` | USB keyboard, tablet, DVD-ROM drive, audio device ([ADR-0099](0099-engine-machines-play-and-record-through-a-usb-audio-device.md), unused from [ADR-0042](0042-virtio-net.md) until then), serial port, relative mouse ([ADR-0113](0113-engine-wheels-turn-by-parts-of-a-notch-and-capture-pointer-holds-a-relative-mouse.md)) | pid.codes' test range | unregistered; pid.codes says test IDs must not ship | pid.codes `1209` | `DeviceIdentifiers.keyboard`, `.tablet`, `.opticalDrive`, `.audio`, `.serialPort`, `.mouse` |
| `OSMates Serial Port` | the serial port's iProduct, which the agent matches | OSMates | needs no registration; part of the bootstrap | USB 2.0, 9.6.1 and 9.6.7 | `DeviceIdentifiers.serialPortProduct`, `protocol::SERIAL_PORT_PRODUCT` |
| `OSMates` | USB iManufacturer of every device | OSMates | needs no registration | USB 2.0, 9.6.7 | `USBDescriptor.manufacturer` |
| `OSMates USB Keyboard`, `OSMates USB Tablet`, `OSMates USB Mouse`, `OSMates DVD-ROM Drive` | the other devices' iProduct | OSMates | free text, no registry | USB 2.0, 9.6.1 and 9.6.7 | `USBHIDDevice.Profile`, `USBMassStorage` |
| `0100` | USB bcdDevice of every device, Windows' `REV_0100` | OSMates | free text, no registry | USB 2.0, 9.6.1 | `USBHIDDevice`, `USBMassStorage`, `USBSerialPort` |
| `OSMates NVMe`, `1.0` | NVMe Identify model and firmware revision, which Windows' disk IDs and Linux's `/dev/disk/by-id` names hold | OSMates | free text, no registry | NVMe 1.4, Identify Controller | `NVMeController` |
| `DVD-ROM Drive`, `1.0` | the drive's INQUIRY product and revision | OSMates | free text, no registry | SPC-3, 6.4.2 | `OpticalDrive` |
| `OSMates` | EDID monitor name, descriptor `FC` | OSMates | free text, no registry | VESA E-EDID 1.4, 3.10.3 | `EDID` |
| serial numbers and UUIDs | NVMe namespace UUIDs and subsystem NQNs; the serials of the serial port, the drives, the battery and SMBIOS; SMBIOS' UUID, the machine's identifier | OSMates, from the machine's identifier | needs no registration | RFC 9562, 5.5 ([ADR-0039](0039-hypervisor-smbios.md)) | `MachineIdentity`, `SMBIOSTables` |
| `OSMATES1`, `OSMATES2`, …; `1`, `2`, `3` | NVMe serial numbers by disk; the keyboard's, the tablet's and the mouse's USB serials | OSMates | free text, no registry | NVMe 1.4, Identify Controller; USB 2.0, 9.6.1 | `HypervisorMachine`, `USBHIDDevice.Profile` |
| `OSMates` | DVD-ROM drive's INQUIRY vendor and VPD 83h T10 designator | OSMates | unregistered with T10 | SPC-3, 6.4.2 and 7.6.3 | `DeviceIdentifiers.t10Vendor`, `OpticalDrive` |
| `OSM`, product `0001` | EDID manufacturer and product, `MONITOR\OSM0001` | OSMates | unregistered; the UEFI Forum issues no more PNP IDs ([ADR-0030](0030-virtio-gpu.md)) | VESA E-EDID 1.4, 3.4 | `DeviceIdentifiers.displayManufacturer`, `.displayProduct`, `EDID` |
| `OSMATE`, `OSMATES `, `OSMA` | ACPI OEM ID, OEM table ID, creator ID | OSMates | unregistered with the UEFI Forum | ACPI 6.5, 5.2.5.3 and 5.2.6 | `DeviceIdentifiers.acpiOEM`, `.acpiOEMTable`, `.acpiCreator`, `ACPITables` |
| `1014:0001` | TPM's `TPM_DID_VID`, or a CRB's `TPM_CRB_INTF_ID` | IBM's PCI vendor ID | borrowed: libtpms reports IBM as the TPM's maker ([ADR-0022](0022-hypervisor-tpm.md)) | TCG PC Client Platform TPM Profile, `TPM_DID_VID` and `TPM_CRB_INTF_ID` | `DeviceIdentifiers.tpmDeviceAndVendor`, `TPMInterface`, `TPMCommandResponseBuffer` |
| `OSMates`, `Virtual Machine Arm64`, … | SMBIOS strings | OSMates | free text, no registry ([ADR-0039](0039-hypervisor-smbios.md)) | SMBIOS 3.1 | `SMBIOSTables` |
| random, locally administered | MAC address | OSMates | needs no OUI | IEEE 802, the locally administered bit | `MACAddress` |
| `060000`, `0C0330`, `010802`, `038000`, `020000`, `018000` | PCI class codes | PCI-SIG | defined, not registered | PCI Code and ID Assignment | each device's `classCode` |
| `03/01/01`, `03/00/00`, `08/06/50`, `EF/02/01`, `02/02/00`, `0A/00/00` | USB classes: keyboard, tablet and mouse, drive, the serial port's association and interfaces | USB-IF | defined, not registered | USB class codes; HID 1.11; CDC 1.2 | `USBHIDDevice`, `USBMassStorage`, `USBSerialPort` |
| `ACPI0007`, `ARMH0011`, `PNP0C0F`, `MSFT0101`, `PNP0C0C`, `ACPI0013`, `PNP0C0A`, `ACPI0003`, `PNP0C02`, `PNP0A08`, `PNP0A03` | ACPI `_HID`s and `_CID` | UEFI Forum's ACPI and PNP lists, Arm, Microsoft | defined, not OSMates' | ACPI 6.5; Arm's and Microsoft's ACPI device IDs | `ACPITables` |
| `OSMT0001` | the VM generation counter's ACPI `_HID`, which Microsoft's paper asks to be the vendor's own | OSMates | unregistered with the UEFI Forum: recorded deviation ([ADR-0064](0064-hypervisor-memory-and-suspend.md)) | ACPI 6.5, 6.1.5; Microsoft's "Virtual Machine Generation ID" | `DeviceIdentifiers.generationCounter`, `ACPITables` |
| `VM_Gen_Counter` | the VM generation counter's `_CID` and `_DDN`, which Windows' `wgencounter.inf` and Linux's vmgenid bind | Microsoft | defined, not OSMates' | Microsoft's "Virtual Machine Generation ID" | `ACPITables` |
| `linux,dummy-virt`, `qemu,fw-cfg-mmio`, `pci-host-ecam-generic`, `arm,pl011`, … | device tree `compatible` strings | Linux's devicetree bindings | defined, not OSMates' | Devicetree bindings | `MachineDescription` |
| `QEMU` | fw_cfg signature, which EDK2's ArmVirtQemu checks | QEMU | defined, not OSMates' | QEMU `docs/specs/fw_cfg.rst` | `FirmwareConfiguration` |
| `0x00141011`, `0x00041031`; `0xB105F00D` | PrimeCell peripheral IDs of the PL011 and PL031, and their cell ID, which Linux's AMBA bus matches | Arm | defined, Arm's parts | Arm's PL011 and PL031 Technical Reference Manuals | `PL011`, `PL031`, `PrimeCell` |
| `0`, `0` | CFI flash's manufacturer and device codes, which read as 0 | none | none | CFI, Intel's command set | `Flash` |
| `0x610F0000` on an M4 Pro | the vCPUs' MIDR_EL1, and its low half as SMBIOS type 4's processor ID | Hypervisor.framework: Arm's implementer code `0x61`, Apple, part 0 ([ADR-0039](0039-hypervisor-smbios.md)) | Apple's, not OSMates'; the engine reads it and sets nothing | Arm Architecture Reference Manual for A-profile, MIDR_EL1; SMBIOS 3.1, 7.5.3 | `VirtualCPU`, `SMBIOSTables` |
| as Hypervisor.framework reports them | GIC distributor's and redistributors' GICD_IIDR, GICR_IIDR and PIDR registers | Hypervisor.framework's GIC | Apple's, not OSMates'; the engine neither sets nor reads them | Arm GIC Architecture Specification, GICv3 and GICv4 | `InterruptController`, `hv_gic_create` |
| `ven_1af4&dev_1050` | the virtio GPU's adapter, which the Windows agent's display code finds | VIRTIO | defined | VIRTIO 1.3, 4.1.2.1 | `osmates-agent/src/display.rs` |

## Consequences

- Guests bind the same drivers. Windows binds NetKVM, viogpudo and viofs through their INFs' compatible ID, as no
  model line names `SUBSYS_11011AF4`: NetKVM ranked `00FF3001`. viogpudo's `FeatureScore` of `F9` still ranks it
  above the basic display driver.
- An installed Windows meets its PCI functions as new devices at the next start, and asks for no restart for them:
  - it boots from the NVMe controller's new instance, and configures every new instance from its driver store at
    that boot. The old instances stay as devices that are not present, except the network adapter's, which the new
    one replaces;
  - the network adapter keeps its name, `Ethernet`, and its network's profile, `Network`, public;
  - `C:` and the volumes keep their letters. The disk is a new instance under the new controller: its instance ID
    holds the controller's prefix, which changed with the controller. That start changed the NQN too, and the run
    did not separate the two; nothing it recorded reads the NQN;
  - viogpudo drives the new GPU at the first boot, and the desktop shows at the machine's 2880x1800 at 200% without
    the agent's `display`;
  - USB devices keep their instances, which their serial numbers name, as the keyboard and the tablet did, so a
    machine's serial port keeps its COM number. The clone's port got another, as a clone's serial port gets a new
    serial ([ADR-0055](0055-windows-suite-on-a-base-install.md)). Other USB IDs, as the test's, make another port
    with another COM number;
  - activation does not change: the machines OSMates installs are not activated
    ([ADR-0039](0039-hypervisor-smbios.md)), and the clone was not after it.
- An installed Linux starts on the new IDs as on the old ones. Ubuntu 26.04 and Debian 13 cloud images on the engine,
  started to cloud-init's end without this change and then twice with it (Evidence):
  - reach the serial console's login prompt; cloud-init reports `done` without errors, no unit fails, and
    `journalctl -b -p err` lists nothing the start before the change did not;
  - bind the same drivers: `nvme`, `virtio-pci` and, on Ubuntu, `xhci_hcd`. Debian's cloud kernel has no xHCI driver,
    with or without this change;
  - keep the network interface's name, `enp0s5`, which follows the slot and which the netplan file cloud-init wrote
    at the first start matches by MAC address, and take the same address from the NAT's DHCP;
  - mount `/` from `nvme0n1p1`: Ubuntu's `fstab` names its file systems by label, Debian's by partition UUID;
  - keep every `/dev/disk/by-id` link: `nvme-OSMates_NVMe_OSMATES1` and `…_1` from model and serial, and
    `nvme-nvme.1b36-…-00000001`, which Linux builds from the Identify VID, serial, model and namespace when it
    ignores the namespace's identifiers, as both kernels still log for `1b36:0010`;
  - see each disk's `subsysnqn` change from `nqn.2014-08.org.nvmexpress:1b361b36OSMATES1…` to the UUID form, which
    the next start keeps. `nvme-subsys0` and `nvme-subsys1` keep their names and one controller each; nothing on
    either install reads the NQN.
- The Windows suite's base lists other devices once this change runs, so the first base run after it marks
  `winbase-409f8a5` and `make windows-base` makes a new one ([ADR-0055](0055-windows-suite-on-a-base-install.md)).
- The serial port's IDs can change in a later build without cutting off an agent, which finds the port by its name.
  An agent built before this change finds it by `1209:0005` and keeps doing so while those are the IDs, so the
  update to this build reaches it.
- pid.codes' test IDs, QEMU's PCI device IDs, the unregistered `OSMates`, `OSM`, `OSMATE`, `OSMA` and the NVMe OUI 0
  ship as the table says. Replacing one is a change of the table and of the code that reads it.
- A new device's IDs go in the table and in `DeviceIdentifiers`; a new PCI function gets OSMates' subsystem from
  `PCIFunction`.
