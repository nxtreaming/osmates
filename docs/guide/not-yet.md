# What isn't there yet

What OSMates doesn't do yet, what's planned and the limits Apple sets. Read it before you install.

## OSMates doesn't do these yet

- USB devices from your Mac don't reach a guest.
- You can't change or eject a disc while the machine runs. Shut the machine down first.
- Linux and macOS machines on Virtualization.framework have no sound.
- Linux machines have no 3D. Windows has none on the GPU: see the [FAQ](faq.md#does-windows-get-3d).
- Linux and macOS machines share no clipboard with your Mac.
- Machines get NAT or a network they share. Bridged and host-only networks aren't there from the app or `vm set`, and neither is IPv6 on NAT.
- Agents read and use controls in Windows and macOS only. A Linux guest has no accessibility tree for `screen_elements`, `vm elements` or `vm act`.
- The library's only Linux desktop is Debian 13 with Xfce. Other desktops install through your user-data.
- A Linux desktop draws at one pixel a point, so a Retina window shows it at twice the size.
- Nothing limits which hosts a guest connects to over its network.
- A key or token a program in the guest uses has to be in the guest.
- The `agent-sandbox` preset keeps the source's network, and the guest's own screen lock.
- An agent that runs an `osmates` command other than `osmates agent` acts as you. That command gets no agent session: no profile, none of the permissions you gave that agent, no lease and no recording. [Let an agent use the command line](agents.md#let-an-agent-use-the-command-line) covers `osmates agent`.

## Also planned

- A Linux desktop's accessibility tree in `screen_elements` and `vm elements`, as in Windows and macOS.
- Leaner reads of the accessibility tree: only the controls an agent can use, a shallow outline to read further by ref, or what changed since an earlier read, each measured in tokens.
- A recipe for running an accessibility driver of your choice in the guest through `vm_exec` with `desktop`, checked on Windows, macOS and a Linux desktop.
- An egress allowlist: domains, addresses and ports a machine may reach. On Linux and macOS, only a machine with an allowlist, or one made with the `agent-sandbox` preset, goes through OSMates' relay. The others keep NAT at full speed.
- A credential proxy: the guest holds placeholders, and the proxy puts in the real values from your Keychain, for hosts on the allowlist only. The values never reach the guest or a tool result.
- The `agent-sandbox` preset with the egress allowlist, and the guest's screen lock off.
- 3D on the GPU after 1.0, for Linux machines and for Windows.
- Free, Pro and Team editions.

## Apple sets these limits

- iCloud and your Apple Account work only in a macOS machine installed from macOS 15 or later. A machine upgraded to 15 from an older macOS gets no iCloud.
- Move a macOS machine to another Mac, or run a second copy of it, and macOS asks you to sign in to iCloud again. In a clone, iCloud may ask too: see [macOS machines](macos.md#use-icloud).
- Virtualization.framework sets a macOS machine's serial number, and there's no way to choose it.
- A macOS 27 machine can enroll in MDM, but by public reports it gets no profiles.
- Virtualization.framework runs at most two macOS machines at once. A third waits when you ask it to; [macOS machines](macos.md#run-two-macos-machines-at-once) says how.
- A Linux disk image starts only from `\EFI\BOOT\BOOTAA64.EFI`, since Virtualization.framework can't add a boot entry. OSMates refuses an image without it.
- Apple silicon runs no Linux kernel built for 64 KiB pages. Its machine shows no console, and the guest agent never answers.

Apple explains the iCloud rules in [Using iCloud with macOS virtual machines](https://developer.apple.com/documentation/virtualization/using-icloud-with-macos-virtual-machines).
