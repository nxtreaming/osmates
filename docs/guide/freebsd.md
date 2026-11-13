# Create a FreeBSD machine

Create a FreeBSD 15.1 machine from FreeBSD's own image. You reach it with SSH and its window.

## Create one

1. Choose **File > New Machine…**.
2. Pick **FreeBSD 15.1**, then click **Continue**.
3. Enter a name. Add an SSH public key.
4. Click **Create**, then start the machine.

In Terminal:

```sh
osmates vm create bsd --image freebsd-15.1 --ssh-key ~/.ssh/id_ed25519.pub
osmates vm start bsd
```

The first machine downloads the image, about 600 MB, and checks FreeBSD's signed checksums.

The first start sets the machine up. If FreeBSD has updates, it installs them and restarts once.

## Sign in

The machine gets an account with your Mac's user name and your SSH keys. Add `--user` to pick another name.

The account has no password. Sign in with SSH:

1. Find the machine's address. Run `osmates vm logs bsd` and look for the line with `bound to`.
2. Run `ssh <user>@<address>`.

In the machine window, sign in at the console as `root`. Root has no password, as in FreeBSD's image. SSH doesn't accept root.

To work as root over SSH, run `su`. Your account is in the `wheel` group, so it can use `su`. Root has no password, so `su` doesn't ask for one.

## What a FreeBSD machine has

A FreeBSD machine runs on OSMates' own engine. It has a display, a keyboard and mouse, sound and network. Snapshots, suspend and clones work as on other machines.

It has no OSMates guest agent. So these don't work on FreeBSD:

- `osmates vm exec`, `osmates vm copy` and the clipboard.
- `osmates ssh`. Use `ssh` with the address, as above.
- Shared folders and port forwards.
- Language, region and keyboard settings. The machine uses the US layout and UTC.

A clone keeps its source's host name and SSH host keys.

After a suspend or a revert to a snapshot with memory, the clock shows the time it was saved. To set it, run `service ntpdate onestart` as root.

## Grow the disk

When you give the machine a bigger disk, FreeBSD doesn't grow its file system by itself. After the machine starts, run as root:

```sh
service growfs onestart
```
