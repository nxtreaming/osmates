# Move a machine from another app

Bring a Windows, Linux or macOS machine from another virtual machine app into OSMates. The original stays unchanged. Its disks are copied as they are now.

## Before you start

- Windows and Linux machines must be for Arm. OSMates refuses x86_64 disks.
- Shut the machine down in its original app. A running machine is refused (see [Import doesn't detect a running machine](known-issues.md#import-doesnt-detect-a-running-machine)).
- Merge disk snapshot layers in the original app first.

## Import a machine

1. Choose **File > Open…** and select the machine's folder or disk. You can also drop it onto the library.
2. Review what comes across and what stays behind.
3. Click **Import**.
4. Start the machine.

In Terminal, `--check` reads the source without importing it:

```sh
osmates vm import --check ~/Machines/Windows-11
osmates vm import ~/Machines/Windows-11 --name win11
```

The [command reference](https://osmates.com/docs/cli/vm/import) lists the other options.

## Move Windows from another app

Prepare the machine before you import it. Without preparation, you install the guest agent by hand after the first start.

OSMates reads VMDK disks with a VMX file, `.hdd` folders, and bundles with a `config.plist` and qcow2 or RAW disks.

### Prepare Windows

1. In the original app, start Windows. Uninstall that app's tools in **Windows Settings > Apps**.
2. Save the preparation disc. In OSMates, choose **From Another App…** in New Machine, then **Save Preparation Disc…**.
3. Attach the disc in the original app. In Windows, open the **OSMATES** drive and run **Prepare for OSMates**.
4. Note the system UUID it prints.
5. Wait for Windows to shut down. Leave it stopped.

In Terminal, save the disc with:

```sh
osmates vm import --preparation-disc ~/Desktop/OSMates.iso
```

The command overwrites an existing file, so use a new file name.

Preparation installs the guest agent, turns hibernation off and suspends BitLocker for one start.

### Import Windows

Follow [Import a machine](#import-a-machine). For a `.hdd` folder, paste the system UUID from preparation. Other source formats supply it.

To have OSMates sign in for you, enter the account password before you click **Import**. In Terminal, pipe it in:

```sh
printf '%s\n' "$PASSWORD" | osmates vm import ~/Machines/Windows-11 --password-stdin
```

A library holds one machine per system UUID. `--new-identity` gives Windows a new PC identity.

CPUs and memory come from the old settings, within what your Mac has.

If you skipped preparation, the **OSMATES** disc shows at each start until the guest agent answers. Sign in, open the disc and run **Install OSMates**.

### Recover access after a Windows import

The import form, `--check` and `osmates vm info` list what stays behind:

- **The old TPM.** Windows Hello PIN, face and fingerprint data, passkeys and work or school keys are gone. Set up Windows Hello again. A Microsoft account needs an internet connection for this.
- **The BitLocker key in the TPM.** Without preparation, Windows can ask for the 48-digit recovery key. Look for it at [Microsoft's recovery-key page](https://aka.ms/myrecoverykey).
- **Firmware settings, snapshots, saved states and other disks.** The old app's tools, shares and network settings also stay.

A Microsoft account that signs in only with Windows Hello has no password to use with the new TPM. Add a password before you import. If the original app encrypts the whole disk, decrypt it there first.

An unprepared machine that used SATA can stop with `0x7B`. Prepare it in the original app and import it again.

Windows may ask you to activate again, because the hardware changed. If Smart App Control blocks the guest agent, see [Allow the Windows guest agent](windows-guest-agent.md).

## Move Linux from another app

OSMates reads the same sources as for Windows, plus ASIF disks in bundles. A single RAW, qcow2 or VMDK disk works too.

### Prepare Linux

1. Check that the disk has `\EFI\BOOT\BOOTAA64.EFI`. For an older Debian or a custom install, run this in the original machine:

   ```sh
   sudo grub-install --force-extra-removable
   ```

2. If the initramfs was built only for the old hardware, rebuild it with virtio support. On Fedora, run `sudo dracut -f --regenerate-all --no-hostonly`.
3. Save the preparation disc as described for Windows. Attach it in the original app.
4. In the machine, install the guest agent as root:

   ```sh
   d=$(findfs LABEL=OSMATES) && mount -o ro "$d" /mnt && sh /mnt/osmates-install
   umount /mnt
   ```

5. Shut the machine down.

The installer only adds the guest agent. Accounts stay as they are.

### Import and start Linux

```sh
osmates vm import --check ~/Machines/Debian
osmates vm import ~/Machines/Debian --user alex
osmates vm start debian --wait agent
```

`--user` names the account to use. Without it, OSMates uses the first account that signs in to the desktop.

- SATA, SCSI and IDE disks become virtio disks. NVMe stays NVMe.
- Accounts, host keys and network settings stay as they were.
- The MAC address stays the same, unless another machine in your library uses it. Add `--new-identity` for a new one.
- Other disks become disk 2 and up. Add `--without-other-disks` to leave them behind.

If the machine loses its network, see [Imported Linux machine has no network](known-issues.md#imported-linux-machine-has-no-network).

To make a fresh machine from the disk instead, with cloud-init and an OSMates account, use **Use as Disk Image…** in the import form. See [Create a Linux machine](linux.md#make-one-from-any-disk-image).

## Move macOS from another app

OSMates imports machines made with Apple's Virtualization framework, in two layouts:

| Source | Required contents |
|---|---|
| Apple's sample layout | `HardwareModel`, `MachineIdentifier`, `AuxiliaryStorage` and `Disk.img` in one folder |
| A supported bundle | A `config.plist` that specifies the Apple backend |

Your Mac must support the machine's original hardware model. OSMates checks before it copies anything.

1. Resume the machine in its original app if it's suspended, then shut it down.
2. Choose **File > Open…** and select its folder.
3. Start the machine in OSMates and sign in.
4. Open **My Shared Files** and install **OSMates Agent.pkg**.

In Terminal:

```sh
osmates vm import --check ~/Machines/VM.bundle
printf '%s\n' "$PASSWORD" | osmates vm import ~/Machines/VM.bundle --password-stdin --user alex
```

The password is optional. `osmates vm sign-in` uses it. For macOS 12, copy the package as described in [Install and use macOS](macos.md#install-an-older-macos).

An imported machine keeps its identifier. Don't run another copy at the same time, including in the original app. The second copy to start gets a new identity, and iCloud asks you to sign in again. `--new-identity` does the same on purpose.
