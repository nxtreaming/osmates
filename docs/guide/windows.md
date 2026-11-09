# Windows machines

Install Windows 11 on your Mac, bring over an existing machine or recover one that won't start. OSMates sets up Windows and signs you in with the account you choose.

## Install Windows

1. Choose File > New Machine…, select Windows 11 for Arm from an ISO File… and click Continue.
2. Click Download from Microsoft and get the Windows 11 multi-edition ISO for Arm64.
3. Choose the ISO under Installation File, or drop it on that row.
4. Name the machine and fill in Password and Verify for its account. Check the edition, region, keyboards and time zone under Windows.
5. Click Create. Once creation finishes, start the machine.

Setup boots from a separate disc made from the ISO's boot files. You don't need to press a key, and the ISO stays unchanged. Setup installs the [Windows guest agent](windows-guest-agent.md), creates a local account and signs it in at the first start.

You need your own Windows license. See [Activate Windows](#activate-windows).

From Terminal, with `PASSWORD` set to the password you want:

```sh
printf '%s\n' "$PASSWORD" | osmates vm create win --image windows --iso Win11_Arm64.iso --password-stdin
osmates vm start win
```

The account uses your Mac's user name. Add `--user` to choose another.

### Replace an ISO that won't install

OSMates checks the ISO before copying it, usually in about a second. A rejected file leaves no machine record; the command exits 65. The reason appears under Installation File, with Microsoft's download link.

Use an Arm64 ISO with Windows build 26100 or later and a supported Windows 11 edition. It needs a UDF volume and one `install.wim` or `install.esd`. Split installation files and x64 images don't work, including Microsoft's x64 Enterprise evaluation.

If the file passes that check but can't start Setup after copying, creation waits for another ISO:

1. Choose Choose the File and Resume….
2. Select an ISO with the same edition and language.

Or run:

```sh
osmates vm create win --resume --iso Win11_Arm64.iso
```

OSMates checks the replacement again.

## Choose the edition, language, region, keyboards and time zone

Choose these in the creation form's Windows section. The command line and the `vm_create` MCP tool accept the same choices.

| Setting | Default and choices |
|---|---|
| Edition | Pro. Microsoft's Arm64 ISO also includes Home and Home Single Language. |
| Language | A display language included in the ISO. Use another ISO for a language it doesn't include. Programs that don't use Unicode follow this language. |
| Region | Your Mac's region, using a format Windows supports. If English in Vietnam isn't available, for example, Windows gets Vietnamese. The form tells you about the substitution. |
| Keyboard | Up to eight enabled Apple layouts from your Mac, with the last layout you used for Latin letters first. |
| Time Zone | Your Mac's zone, mapped to a Windows zone, or UTC if there's no match. |

Home needs your product key at creation. With `--product-key-stdin`, put it on the line after the password. OSMates keeps it in Keychain until creation finishes. Windows uses it to activate once online.

Pro for Workstations, Pro Education, Education and Enterprise start as Pro. At the first sign-in, a published Microsoft setup key changes the edition. That key doesn't activate Windows. Enter your own key in Windows Settings > System > Activation.

For example:

```sh
printf '%s\n' "$PASSWORD" | osmates vm create win --image windows --iso Win11_Arm64.iso --password-stdin \
    --edition education --region en-DE --keyboard 0000040C --time-zone Europe/Berlin
```

`--keyboard` accepts comma-separated keyboard IDs such as `0000040C`, language-and-keyboard pairs such as `0409:0000040C`, or languages such as `fr`. The first is the default. If it can't type Latin letters, US comes first so OSMates can type your sign-in password. Machines created by agents use US.

`--time-zone` accepts Windows or IANA zone names. `osmates vm info win` shows the installation choices and the edition Windows reports now.

## Move Windows from another app

You can import Windows 11 for Arm with its programs, files and system UUID. OSMates reads VMDK disks with a VMX file, `.hdd` folders and bundles with a `config.plist` and qcow2 or RAW disks. It copies the current disk state and leaves the original unchanged.

### Prepare the machine

1. In the original app, start Windows and uninstall that app's tools in Windows Settings > Apps.
2. In OSMates, choose From Another App… in New Machine, then Save Preparation Disc…. Or save it from Terminal:

   ```sh
   osmates vm import --preparation-disc ~/Desktop/OSMates.iso
   ```

3. Attach that disc in the original app. In Windows, open the OSMATES drive and run Prepare for OSMates.
4. Keep the system UUID it prints and copies. Wait for Windows to shut down, then leave it stopped in the original app.

Prepare for OSMates installs the guest agent, sets the NVMe driver to start at boot and turns hibernation off. It also suspends BitLocker for one start.

The command overwrites an existing preparation disc immediately, so use a new file name. The app replaces a file only after the new disc is complete.

### Import the machine

1. Choose File > Open… and select its folder, or drop the folder on the library. From Another App… in New Machine opens the same form.
2. Review what comes across and what stays behind.
3. For a `.hdd` folder, paste the system UUID from Prepare for OSMates. Other supported settings files supply it themselves.
4. Enter the account password if you want OSMates to sign in for you, then click Import.
5. Start the imported machine.

From Terminal:

```sh
osmates vm import --check ~/Machines/Windows-11
printf '%s\n' "$PASSWORD" | osmates vm import ~/Machines/Windows-11 --password-stdin
osmates vm start windows-11
```

`--check` reads the source without importing it. Use `--system-uuid` for a UUID you copied, or `--new-identity` to give Windows a new PC identity. A library accepts only one machine per system UUID.

Processors and memory come from the old settings, within your Mac's limits. The optional password stays in Keychain. The account name appears when the guest agent reports who signed in.

At the first start, the prepared guest agent answers at the sign-in screen. OSMates takes a snapshot, then installs its drivers so the network works before sign-in.

If you skipped preparation, the OSMATES disc appears at each start until the guest agent answers. Sign in, open the disc and run Install OSMates.

### Recover access after an import

The import form and `--check` list what stays behind. You can read it again in the import result, `osmates vm info` or the library's Info inspector.

- The old TPM stays behind, including Windows Hello PIN, face and fingerprint data, passkeys and work or school keys. Set up Windows Hello again; a Microsoft account needs an internet connection for this.
- BitLocker's TPM key stays behind. Without preparation, Windows may ask for the 48-digit recovery key. A key saved to your Microsoft account is at [Microsoft's recovery-key page](https://aka.ms/myrecoverykey).
- Firmware settings, snapshots, saved states and other disks stay behind, along with the old app's tools, shares and network settings.

Prepare a Microsoft account set to Windows Hello sign-in only before importing: it has no password for the new TPM. If the original app encrypts the whole disk, decrypt it there first. Encryption of only its TPM files doesn't require this.

A machine that used SATA may stop with `0x7B` if it wasn't prepared. Prepare it in the original app and import it again.

Windows may need activation again because most of its hardware changed. Smart App Control may block the unsigned guest agent; Prepare for OSMates reports that and continues. See [Allow the Windows guest agent](windows-guest-agent.md).

## Sign in

Use the password saved in Keychain:

```sh
osmates vm sign-in win
```

OSMates types once the login or lock screen's password box is ready. This can take up to a minute after a slow start. It types nothing if the account is already signed in.

## Type on the guest's keyboard layout

`osmates vm type`, the `type_text` MCP tool and sign-in use the current Windows layout reported by the guest agent. Dead keys and AltGr are recognised, but letters needing two keystrokes, such as French ê, are pasted by the default `--method auto`.

Agent shortcuts follow letters on that layout, so Ctrl+A selects all on a French keyboard. Other keys use their US positions.

If Windows can't report its layout and the machine was installed with a non-US keyboard, OSMates types nothing. If the sign-in keyboard can't type your password, change it in Windows, then update Keychain:

```sh
osmates vm password win
```

## Change the display

The display starts at 2880 × 1800 pixels at 200%, in a window of 1440 × 900 points. Resize the window, or run:

```sh
osmates vm resize win 1920x1200 --scale 1
```

Windows accepts the scale on the desktop and draws at it after the next sign-in.

## Hear and record sound

Windows uses OSMates Audio speakers and a microphone through its own USB audio driver. Playback follows your Mac's selected output.

Change sound from the window's Sound button, I/O > Sound or Machine Settings… > Sound. From Terminal:

```sh
osmates vm set win --mute
osmates vm set win --no-mute
osmates vm set win --microphone
```

The microphone starts off on every new machine and clone. With it off, Windows records silence. Turning it on makes macOS ask once for microphone access.

Windows hears silence while that question waits, after you refuse access or while an agent drives the machine. Change your answer on your Mac in System Settings > Privacy & Security > Microphone.

Machines created or cloned by agents, including temporary runs, start muted. `osmates vm info win` shows playback, its output and its delay.

## Run programs and copy files

The guest agent runs as a Windows service and connects over USB serial. Programs run as LocalSystem by default:

```sh
osmates vm exec win -- cmd.exe /c ver
```

Add `--desktop` to run as the signed-in user on their desktop. Add `--arch x64` to run a program's x64 code. See [Copy files and share folders](files.md) for shares, drag and drop and clipboard use.

## Use a disc

Insert a disc from the machine window, the library or `osmates vm disc insert`. See [Insert a disc](app.md#insert-a-disc). Explorer shows an empty DVD drive until you insert one. Windows reads a new disc within a second and a disc change immediately.

Eject it in Explorer or OSMates. If a program locks the drive, Explorer's Eject does nothing. OSMates waits 10 seconds and offers Eject Anyway. The command exits 75; add `--force` to eject anyway.

A disc on an external volume keeps that volume busy until you eject it or shut down the machine.

## Take snapshots

Windows snapshots save the disk. Add `--memory` to save memory too. See [Save and restore a machine](snapshots.md).

## Stop Windows

```sh
osmates vm stop win
```

The guest agent shuts Windows down. If it can't, OSMates presses the virtual power button.

When the guest agent accepts shutdown, or Windows shows an update in progress, OSMates waits while progress continues, for up to two hours. `osmates vm info win` shows progress.

Without the guest agent or an update in progress, Windows gets 30 seconds after the power-button press. `osmates vm stop win --force` turns it off immediately. Forcing it off during an update can leave Windows unable to start.

## Get Windows back when it won't start

After two failed starts, Windows enters Windows RE. It may wait for you or roll back an interrupted update, then boot after a restart or at the next start.

OSMates stops a machine after five consecutive restarts within three minutes each. It counts restarts before the guest agent answers, or with a stop code on screen. `osmates vm info win` shows the code's number; `osmates vm events win` shows its name.

Windows RE may need your BitLocker recovery key. While Windows still runs, `manage-bde -protectors -get C:` shows it. Check [your Microsoft account](https://aka.ms/myrecoverykey) for a saved copy.

A machine pauses if its TPM can't save state and refuses guest requests until it can. If TPM state changed outside OSMates, the machine won't start. `osmates vm info win` names the file and the two recovery choices.

## Get new drivers

OSMates includes virtio-win 0.1.302 drivers for the display, network and shared folders. Shares also use WinFsp 2.1. Windows Setup installs them, and `osmates vm info win` shows their versions and installation date.

After an OSMates update with newer drivers, start Windows from its disk. OSMates then:

- Saves a disk snapshot named `Before Windows drivers <set>, <date and time>`. If this start already saves a snapshot for the new OSMates version, it uses that one.
- Waits for the guest agent, then installs the drivers. The window says Installing Windows Drivers. Display and network may disappear briefly; shares stop during installation, which takes about a minute.
- Lets waiting commands continue when installation finishes. This includes `vm start --wait agent` and the `vm_start` MCP tool.

A machine with no recorded driver set gets the same update. `osmates vm events win` shows each step, and `osmates vm info win` keeps the result. Revert to the snapshot to undo it.

If the snapshot fails, Windows starts without the update and tries again at the next start. Resuming saved memory installs nothing. If Windows restarts during installation, the guest agent tries once more when it reconnects.

To reinstall at the next start from disk:

```sh
osmates vm start win --install-drivers
```

After reverting to an older snapshot, OSMates deliberately leaves newer drivers out until you use `--install-drivers`. The command reports this in `vm info`.

OSMates doesn't take a snapshot before drivers installed by you or Windows Update. Its own driver set replaces older versions and resets the shared-folder service.

## Start with the basic display

If the display driver stops, Windows falls back to its firmware display at 1024 × 768. The window says Basic Display, and `osmates vm events win` reports the fallback. Screenshots, input and `vm exec` still work.

If a driver update caused the problem, revert to the snapshot taken before it. To start once without the virtio GPU, press Option while choosing Machine > Start with Basic Display, or run:

```sh
osmates vm start win --basic-display
```

That start can't resize, suspend or install drivers. The next normal start restores the GPU and the machine's display size.

## Activate Windows

Enter your key in Windows Settings > System > Activation, or supply it during creation for Home. Windows activates itself. OSMates never activates Windows or runs `slmgr`; the setup keys used to change editions don't activate it.

Each Windows instance needs its own license. Windows 11 Pro product keys work for both x64 and Arm. See [Microsoft's licensing guidance for Macs](https://support.microsoft.com/en-us/windows/options-for-using-windows-11-with-mac-computers-with-apple-m1-m2-and-m3-chips-cd15fd62-9b34-4b78-b0bc-121baa3c568c).

A digital license is tied to hardware. After a hardware change, try the activation troubleshooter's I changed hardware on this device recently option. Microsoft doesn't publish which hardware changes count. See [Reactivate Windows after a hardware change](https://support.microsoft.com/en-us/windows/reactivating-windows-after-a-hardware-change-2c0e962a-f04c-145b-6ead-fb3fc72b6665).

| Change | Hardware Windows sees |
|---|---|
| Restart, shut down or start | Unchanged. |
| Revert a snapshot | Restored disk, firmware settings and TPM. Hardware stays the same; VM Generation ID changes. |
| Move on the same volume | Unchanged. |
| Move to another volume | New VM Generation ID. |
| Run on another Mac | Same processor name, maker and ID; caches and features follow that Mac. |
| Change CPUs or memory | New processor and memory configuration. |
| Clone | New machine ID, SMBIOS serial numbers, MAC address, disk IDs and VM Generation ID. The disk and its serial number, TPM, computer name and KMS client machine ID come from the source. |
| Import from another app | Same system UUID; new maker, serial numbers, TPM, MAC address and firmware. |

A clone is another PC and needs its own license; `vm clone` tells you this too. After creation, OSMates keeps a machine's ID, serial numbers, MAC address and processor identity unchanged.

Activation after reverts or moves, on another Mac, with retail or volume keys, and at KMS renewal hasn't been tested.

## Check the virtual hardware

Windows runs on OSMates' own engine. `osmates vm info win` shows its hardware and state.

- Secure Boot starts with PC keys and revocations current for 2026. Windows updates them itself.
- TPM 2.0 state is checked at every start and saved as a complete file.
- The NAT network uses virtio-net; the display uses a virtio GPU.
- A virtual power button shuts Windows down. On a Mac with a battery, charge and charging follow your Mac.
- The machine identifier is its SMBIOS UUID. A clone gets a new one.
- The processor is named OSMates Virtual CPU. Its name, maker and ID stay the same across Macs and updates. Windows' reported speed may differ by Mac or macOS version.
- The clock keeps local time in Windows' time zone. It survives stops, reverts and clones. Later changes to your Mac's zone don't change it.

To rename the processor:

1. Shut the machine down.
2. Open Machine Settings… > Hardware.
3. Enter a name in Processor Name.

From Terminal:

```sh
osmates vm set win --processor-name "<name>"
```

Windows shows the new name from the next start. Clones keep the name.
