# Linux machines

Pick Debian, Ubuntu or Fedora. OSMates fetches the image, checks it and adds your account. You can also bring your own arm64 disk image, as a file or an https URL. Linux machines run on Apple's Virtualization.framework.

## Create one

```sh
osmates vm images
osmates vm create dev --image debian-13 --memory 4G --disk 32G --ssh-key ~/.ssh/id_ed25519.pub
osmates vm start dev --wait agent
```

The images are Debian 13, Ubuntu 26.04 LTS and Fedora 44. Debian 13 is the default.

- The first machine from an image downloads it, and checks it against the vendor's checksums.
- cloud-init adds an account named after you, with sudo and the SSH keys you pass. `--user` picks another name.
- `--wait agent` returns once the guest agent answers. It prints the guest's addresses, and whether it reaches the internet, resolves names and has its clock set.

## Make one from any disk image

`--image` also takes the path of an arm64 disk image, or its https URL:

```sh
osmates vm create web --image https://download.opensuse.org/distribution/leap/16.0/appliances/Leap-16.0-Minimal-VM.aarch64-Cloud.qcow2 \
    --checksum https://download.opensuse.org/distribution/leap/16.0/appliances/Leap-16.0-Minimal-VM.aarch64-Cloud.qcow2.sha256
osmates vm create box --image ~/Downloads/alpine.qcow2
```

- A URL needs `--checksum`: `sha256:<hex>`, `sha512:<hex>`, a bare digest, or the URL of the vendor's checksum file. Without one, OSMates downloads nothing. When it finds a checksum file beside the image, the error names it.
- A file is read where it is. A second machine from the same file or URL starts from the image OSMates already unpacked.
- OSMates reads qcow2, RAW, RAW or tar in xz, and ASIF. It goes by what's in the file, not its name.
- A qcow2 image with zstd, a backing file or an external data file needs `qemu-img convert` first. OSMates' error gives the command.
- It refuses an image a new machine's firmware can't start, such as an x86_64 one, and says why.
- The machine's disk is at least the image's size.
- Some images can't run on a Mac at all. [What isn't there yet](not-yet.md#apple-sets-these-limits) says which.

[The app](app.md#create-a-machine) makes these machines too.

## Add your own user-data

`--user-data` hands cloud-init your own user-data, on any Linux machine:

```sh
osmates vm create api --user-data setup.yaml
```

- cloud-init applies it at the first boot, with OSMates' account and the guest agent. Where both set a value, such as the host name, yours wins.
- On Fedora, and other images whose cloud-init prefers the fully qualified name, `hostname` alone keeps the machine's name. Add `fqdn`, or `prefer_fqdn_over_hostname: false`.
- It takes up to 1 MiB of anything cloud-init reads: cloud-config, a script, a MIME document and the rest, gzipped too. OSMates refuses a file cloud-init would ignore.
- A clone doesn't run it again.
- User-data that writes `users` as a string or a map leaves the machine without OSMates' account.
- User-data that turns off cloud-init's users or per-boot scripts leaves the machine without OSMates' account or the guest agent.

## Install the guest agent by hand

An image without cloud-init still boots, and you use it through its screen. Give it one with `--display`. Its first boot may ask questions before the login prompt, as Debian 13 nocloud's does: Return skips each, but give root a password when it asks for one, or root is locked and you can't log in.

The guest agent never answers there. Once the machine has run three minutes without it, or `osmates vm start --wait agent` gave up, `osmates vm info` gives a command. Run it as root in the guest, and it installs the guest agent from the machine's seed. The library shows the same command, with Copy.

The guest agent runs under systemd or OpenRC. Without it, OSMates can't run programs, copy files, share folders or forward ports, and `osmates ssh` can't find the guest.

## Run programs and copy files

The guest agent answers over vsock, so the guest needs no network or SSH key for it. Programs run as root unless you name an account:

```sh
osmates vm exec dev -- uname -a
osmates vm exec dev --user "$USER" -- sh -c 'echo $HOME'
osmates vm copy notes.txt dev:/tmp/
osmates vm copy dev:/tmp/notes.txt .
```

[Files, the clipboard and shared folders](files.md) has more.

## Reach it over SSH

Library Linux machines take ssh without any setup:

```sh
osmates ssh dev
```

[Network, forwarded ports and SSH](network.md#reach-a-machine-with-ssh) has the details.

## Give it a display

Library Linux machines are servers with a console, marked Headless. `--display` gives a new machine a screen, a keyboard and a pointer:

```sh
osmates vm create desk --display 1600x900
```

A Linux machine with a display saves its memory only while its guest drives the USB controller of that keyboard and pointer. The library's images do. Without that driver, Suspend shuts the machine down, and snapshots keep its disks only.

`osmates vm type` can't paste into Linux yet, so use `--method keys` there. Linux guests share no clipboard with your Mac yet.

## Read a kernel panic

A guest whose kernel panics and doesn't come back leaves its machine `failed`. `osmates vm events <vm>` and `osmates vm logs <vm> --source console` show the kernel's message. That needs the kernel's messages in the console log. The library's images write them there from their second boot. [Some images don't](known-issues.md#some-linux-images-keep-kernel-messages-off-the-console-log).

## Find its files on your Mac

Machines live in `~/Library/Application Support/OSMates/Machines`, and downloaded images in `~/Library/Caches/OSMates/Images`.
