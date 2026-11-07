# Windows machines

Install Windows 11 without touching the keyboard. Give OSMates the Windows 11 Arm64 ISO from Microsoft, and Windows installs itself in the edition you pick, with your Mac's region, keyboards and time zone, and signs you in.

## Install Windows

Download the Windows 11 Arm64 ISO from Microsoft: it's the "multi-edition ISO for Arm64". The app's Download from Microsoft… link opens the page. Then create the machine with New Machine… in the app, where you can also drop the ISO on the Installation File row, or:

```sh
echo "$PASSWORD" | osmates vm create win --image windows --iso Win11_Arm64.iso --password-stdin
osmates vm start win
```

- Windows gets a local account with your user name and that password. `--user` picks another name.
- Setup boots from a disc of the ISO's boot files, so nobody has to press a key. The ISO itself stays as it is.
- Setup installs OSMates' guest agent, which [isn't signed](windows-guest-agent.md).
- The first start signs the account in.

You need your own license: OSMates installs Windows without activating it. See [Activation](#activation).

OSMates reads the ISO before it copies anything, through the file you handed it, in about a second. A file it can't install from is refused right away, with the reason and Microsoft's page: one with no UDF volume, no `install.wim` or `install.esd`, Windows split into several files, Windows for x64 PCs (Microsoft's Enterprise evaluation is x64 only), a build older than 26100, or no Windows 11 edition OSMates installs. Nothing is recorded, and the command exits 65. The creator shows the reason under the Installation File row. A file that passes and still can't start Setup is refused once it's copied, and the creation waits for another file: Choose the File and Resume…, or `osmates vm create win --resume --iso <file>`. A file handed again on resume is read again, and must hold the same edition in the same language.

## Move Windows from another app

Bring a Windows 11 for Arm machine over from another Mac app, with its programs, files and system UUID. OSMates reads VMDK disks with a VMX file, `.hdd` folders, and bundles with a `config.plist` and qcow2 or RAW disks. It converts the disk's current state and never changes the original.

Prepare the old machine first:

1. Uninstall the other app's tools in Windows.
2. Save the OSMATES disc: Save Preparation Disc… in the import form, or `osmates vm import --preparation-disc ~/Desktop/OSMates.iso`. In the app, a file you choose to replace is replaced only once the new disc is whole. The command writes over an existing file straight away, so give it a new file name. Attach the disc to the machine in its app and start Windows.
3. Open the OSMATES drive and run Prepare for OSMates. It installs OSMates' agent, has the NVMe driver start at boot, turns hibernation off, suspends BitLocker for one start, prints the system UUID and copies it, then shuts Windows down.
4. Don't start the machine in its app again.

Then import it with File > Open…, From Another App… in New Machine…, by dropping its folder on the library, or:

```sh
osmates vm import --check ~/Machines/Windows-11
echo "$PASSWORD" | osmates vm import ~/Machines/Windows-11 --password-stdin
osmates vm start windows-11
```

- `--check` says what OSMates found and what stays behind, and imports nothing.
- The machine keeps the system UUID Windows saw: from the VMX file or `config.plist`, or the one you paste with `--system-uuid`, which Prepare for OSMates printed. A `.hdd` folder never says it, so paste it. `--new-identity` gives the machine a new one, and Windows sees another PC.
- A library holds one machine per system UUID. Import a second copy with a new identity.
- Processors and memory come from the old machine's settings, within what your Mac gives a machine.
- The password is optional. OSMates keeps it in your Keychain to sign in. The account's name shows once the agent reports who signed in.

At the first start the agent answers at the sign-in screen. OSMates saves the machine as a snapshot, then installs its drivers, so the network works before you sign in. A machine you didn't prepare gets the OSMATES disc at each start until its agent answers: sign in to Windows, open the OSMATES drive and run Install OSMates.

What stays behind. The form and `--check` list it before the import, and the import's result, `osmates vm info` and the library's Info inspector after it:

- The other app's TPM, with Windows Hello's PIN, face and fingerprint, passkeys and work or school keys. Windows asks you to set the PIN up again, which a Microsoft account does online.
- BitLocker's key, sealed to that TPM. Prepare for OSMates suspends BitLocker for one start; without it, Windows asks for the 48-digit recovery key, which a Microsoft account keeps at [aka.ms/myrecoverykey](https://aka.ms/myrecoverykey).
- The firmware's settings, the other app's snapshots and saved states, other disks, its tools, shares and network settings.

A Microsoft account set to Windows Hello sign-in only has no password to sign in with on a new TPM, so prepare that machine first. An app that encrypts the whole disk, not only the TPM's files, has to stop encrypting it before the import. A Windows that started from SATA and wasn't prepared can stop with 0x7B; prepare it and import it again.

Windows may ask to be activated again: OSMates keeps the system UUID, but the rest of the hardware is new. See [Activation](#activation). Smart App Control blocks OSMates' agent, which [isn't signed](windows-guest-agent.md); Prepare for OSMates says so and goes on. Remove the other app's tools with Settings > Apps if you didn't before.

## Choose the edition, language, region, keyboards and time zone

The creator's Windows section, `vm create`'s options and `vm_create` take the same choices. Each starts at what the ISO holds and your Mac's settings:

```sh
echo "$PASSWORD" | osmates vm create win --image windows --iso Win11_Arm64.iso --password-stdin \
    --edition education --region en-DE --keyboard 0000040C --time-zone Europe/Berlin
```

- Edition: Pro by default. Microsoft's Arm64 ISO holds Home, Home Single Language and Pro. Home needs your product key: pass `--product-key-stdin`, and the key goes on the line after the password. It goes in the Keychain until the machine is made, and activates Windows once it's online. Pro for Workstations, Pro Education, Education and Enterprise install Pro, and the first sign-in upgrades it with Microsoft's published setup key for that edition, which activates nothing; enter your key for them in Settings > System > Activation once Windows runs. OSMates never activates Windows.
- Language: the ISO's. Another display language needs Microsoft's ISO in that language. Programs that don't use Unicode follow it.
- Region formats: your Mac's, as Windows names them. A Mac set to a language and region Windows has no formats for, such as English in Vietnam, gets the region's own language, Vietnamese; the creator says so.
- Keyboards: your Mac's enabled Apple layouts, at most 8, the one you last typed Latin letters with first. `--keyboard` takes keyboard IDs such as `0000040C`, pairs such as `0409:0000040C`, or languages such as `fr` for the language's default keyboard, comma-separated, the first the default. When the first can't type Latin letters, US comes first, so that OSMates can type your password at the sign-in screen. Machines that agents make get the US keyboard.
- Time zone: your Mac's, mapped to Windows' zone, or UTC when Windows has none for it. `--time-zone` takes a Windows zone or an IANA one.

`osmates vm info win` shows what Windows was installed with, beside the edition Windows reports now.

## Type on the guest's keyboard layout

`osmates vm type`, `type_text` and signing in type on the layout Windows uses right now, as its guest agent reports it, with dead keys and AltGr. Letters that need a dead key and a second key, such as ê on a French keyboard, aren't typed: `--method auto`, the default, pastes them. An agent's shortcuts follow the letters on Windows' layout, so Ctrl+A selects all on a French keyboard too; other keys stay where they are on a US keyboard. If Windows can't tell its layout and was installed with another keyboard than US, nothing is typed. A password Windows' keyboard can't type at the sign-in screen is refused: change it in Windows, then tell OSMates with `osmates vm password`.

## Know what the machine has

- Secure Boot, with the keys and revocations of a PC sold in 2026. Windows keeps them current itself.
- A TPM 2.0. OSMates checks its state at each start, and never leaves it half written.
- A NAT network on a virtio-net device, and a display on a virtio GPU, with virtio-win's drivers. The app carries them.
- A power button.
- On a Mac with a battery, battery and charging that mirror your Mac.
- The machine's identifier as its SMBIOS UUID, which `osmates vm info` shows. A clone gets its own.
- A processor named OSMates Virtual CPU, with the same name, maker and ID on any Mac and after any update. Windows shows a speed of its own, which can differ on another Mac or macOS. Rename it while the machine is shut down, with `osmates vm set win --processor-name "..."`; the app shows no processor name in the first beta. A clone keeps it.
- A clock that keeps local time, as on a PC, in the zone Windows is set to. It starts in the zone Windows was installed with, and later changes of your Mac's zone never reach it. The clock carries over a stop, a revert and a clone.
- Speakers and a microphone, OSMates Audio, on Windows' own USB audio driver. See [Hear and record sound](#hear-and-record-sound).

## Hear and record sound

Windows plays through your Mac's output, and follows it when you pick another one. Mute a machine from the Sound button in its window, I/O > Sound, the Sound pane of Machine Settings, or the command line:

```sh
osmates vm set win --mute
osmates vm set win --no-mute
```

The machine's microphone is off on every new machine and clone, and Windows records silence. Turn it on and macOS asks once whether OSMates may use your microphone:

```sh
osmates vm set win --microphone
```

Windows then hears your Mac's microphone while it records, and silence while macOS asks, after a no, or while an agent drives the machine. You can change macOS's answer in System Settings > Privacy & Security > Microphone. Machines that agents make or clone, and throwaway runs, start muted. `osmates vm info win` shows what plays, where and how late.

## Change the display

The display starts at 2880x1800 at 200%, a window of 1440x900 points. Drag the window, or set a size:

```sh
osmates vm resize win 1920x1200 --scale 1
```

Windows takes a new scale on your desktop, and draws at it from the next sign-in.

## Sign in

`osmates vm sign-in` types the account's password from your Keychain at the login or lock screen. It types nothing when the account is signed in already. It types once the login screen's password box has the keyboard, which can take up to a minute after a slow start.

```sh
osmates vm sign-in win
```

## Run programs and copy files

The guest agent runs as a Windows service and answers over a USB serial port. Programs run as LocalSystem, unless `--desktop` runs them as the user at the screen:

```sh
osmates vm exec win -- cmd.exe /c ver
osmates vm copy notes.txt 'win:C:\Users\Public\'
```

`--desktop` opens a program on the user's desktop, and `--arch x64` runs a program's x64 code. [Files, the clipboard and shared folders](files.md) covers shares, drag and drop and the clipboard.

## Use a disc

Explorer shows the machine's DVD drive, empty until you insert a disc from the machine's window, the library or `osmates vm disc insert` ([The app](app.md#insert-a-disc)). Windows reads a new disc within a second, and a change at once.

Explorer's Eject takes the disc out, and so does Eject in OSMates. A program that locks the drive keeps the disc: then Explorer's Eject does nothing, and OSMates' Eject waits 10 seconds and offers Eject Anyway, or exits 75 on the command line, where `--force` takes it out.

A disc on an external volume keeps that volume busy until you eject the disc or shut the machine down.

## Stop Windows

`osmates vm stop` has the guest agent shut Windows down. When the guest agent can't, it presses the power button.

- A Windows whose guest agent took the shutdown, or that shows it's installing updates, isn't turned off while it makes progress. That lasts up to 2 hours, and `vm info` says how far it is.
- Without its guest agent, Windows gets 30 seconds after the press, unless it shows it's installing updates.
- `vm stop --force` turns the machine off at once. While Windows installs updates, that can leave it unable to start.

## Get Windows back when it won't start

A Windows that restarts 5 times in a row, each within 3 minutes, is turned off. That counts restarts before its guest agent answered, or with a stop code on screen. `vm info` gives the stop code's number and `vm events` its name.

After two failed starts, Windows goes to Windows RE, as a PC does. Windows RE waits there, or rolls back an update that a cut left half done. Then Windows boots, after a restart or at the next start.

With BitLocker on, Windows RE may ask for the drive's recovery key. While Windows still starts, `manage-bde -protectors -get C:` shows it. A key saved to a Microsoft account is at aka.ms/myrecoverykey.

A machine whose TPM can't save its state pauses until it can, and refuses requests to the guest meanwhile. One whose TPM state was changed outside OSMates doesn't start. `vm info` names the file and the two ways out.

## Get new drivers

Windows' drivers for the virtio GPU, network and shared folders come from virtio-win, and the shares also need WinFsp. The app carries them, and Setup installs them. `osmates vm info win` names the set the machine has, and when it got it:

```text
Windows drivers: virtio-win 0.1.302 and WinFsp 2.1, since setup.
```

When an update of OSMates brings newer drivers, each Windows machine's next start from its disk installs them, once. A Windows machine made before this release has no record of its set and gets it the same way:

1. OSMates saves the stopped machine's disk as the snapshot `Before Windows drivers <set>, <date and time>`. A start that saves the machine for the new version uses that snapshot instead.
2. Windows starts, and once its guest agent answers, the agent installs the drivers. The display and the network go away for a moment, and shared folders stop until it's done. It takes about a minute.
3. Then the guest agent serves: `vm start --wait agent`, `vm_start` and commands sent meanwhile wait for it. The window says Installing Windows Drivers while it runs.

`vm events` says what each step did, and `vm info` keeps it. Revert to the snapshot to undo it. If the snapshot can't be taken, Windows starts without the new drivers and the next start tries again. A start that resumes saved memory installs nothing. Windows restarting during the install, as a new machine's first start does, gets one more try when its agent answers again.

To install the drivers again, at the next start from the disk:

```sh
osmates vm start win --install-drivers
```

A revert to a snapshot from before a set leaves it out on purpose: `vm info` says so, and only `--install-drivers` brings it back. OSMates takes no snapshot before drivers Windows Update or you install. Its own set replaces older versions of its drivers and resets the shares' service.

## When the display driver fails

If the GPU's driver stops, Windows falls back to its basic display, which draws on the firmware's framebuffer at 1024x768. The window shows it, the window's subtitle says Basic Display, and `vm events` says the display fell back. Screenshots, input and `vm exec` keep working at that size.

- If a driver update broke the display, revert to the snapshot taken before it.
- To start a machine once without its virtio GPU, hold Option and choose Machine > Start with Basic Display, or:

```sh
osmates vm start win --basic-display
```

Windows then runs on its basic display, as a PC with its graphics card out. You can't resize it or suspend it, and it installs no drivers. The next normal start has the GPU and the machine's size again.

## Activation

OSMates never activates Windows and never runs `slmgr`. The editions that install as Pro get their own edition's published setup key at the first sign-in, which activates nothing. Windows activates itself with the key you give it, as on any PC: the one you pass at creation for Home, or the one you enter in Settings > System > Activation.

Microsoft says a digital license "associates itself with your device's hardware", and that after significant hardware changes, "such as replacing your motherboard", the activation troubleshooter's "I changed hardware on this device recently" can reactivate Windows ([Reactivating Windows after a hardware change](https://support.microsoft.com/en-us/windows/reactivating-windows-after-a-hardware-change-2c0e962a-f04c-145b-6ead-fb3fc72b6665)). Microsoft doesn't publish which hardware counts. For Windows 11 on a Mac, Microsoft says "A unique license is required for each instance of Windows 11 Pro, either on hardware or in a virtual machine" and "Windows 11 Pro product keys are platform agnostic (x64 vs Arm)" ([Options for using Windows 11 with Mac computers](https://support.microsoft.com/en-us/windows/options-for-using-windows-11-with-mac-computers-with-apple-m1-m2-and-m3-chips-cd15fd62-9b34-4b78-b0bc-121baa3c568c)).

What Windows sees when you change the machine:

| Change | What Windows sees |
|---|---|
| Restart, shut down, start | Nothing changes. |
| Revert to a snapshot | The disk, the firmware's settings and the TPM are the snapshot's. The hardware stays; the VM Generation ID changes. |
| Move the machine on the same volume | Nothing changes. |
| Move it to another volume | The VM Generation ID changes. |
| Run it on another Mac | The processor's name, maker and ID stay; its caches and features follow that Mac. |
| Change its CPUs or memory | The processor and memory Windows reads change. |
| Clone it | A new machine ID, SMBIOS serial numbers, MAC address, disk IDs and VM Generation ID, with the source's disk and its serial number, TPM, computer name and KMS client machine ID. Windows sees another PC, which needs a license of its own. |
| [Import it from another app](#move-windows-from-another-app) | The system UUID stays. The maker, serial numbers, TPM, MAC address and firmware are new. |

`vm clone` of a Windows machine says so too. OSMates never changes a machine's ID, serial numbers, MAC address or processor after it's made. Whether an activated Windows stays activated after a revert, a move on the same volume or to another volume, on another Mac, with a retail or volume key, or at a KMS renewal hasn't been tested.

## Take snapshots

Windows snapshots hold the disk, and with `--memory` the memory too. [Snapshots, clones and suspend](snapshots.md) has the details.
