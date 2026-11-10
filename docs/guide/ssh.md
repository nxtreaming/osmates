# Connect with ssh and forward ports

Open a shell in a machine, use its name in any SSH tool, or forward a port of the machine to your Mac.

## Forward a port to your Mac

To reach a server in the machine at `localhost:8080` on your Mac:

```sh
osmates vm set dev --forward 8080:80
```

This connects port 8080 on your Mac to port 80 in the machine. It stays in place across starts and needs no guest address or firewall rule. It also reaches servers that listen only on the guest's loopback.

Add `/udp` for UDP, or give a guest address:

```sh
osmates vm set dev --forward 15353:53/udp
osmates vm set dev --forward 9000:[::1]:9000
```

List forwards with `osmates vm info dev`. Remove one:

```sh
osmates vm set dev --unforward 8080
```

### Limits

- Forwarded ports listen on `127.0.0.1` and `::1` only. Other computers can't reach them.
- Ports below 1024 are refused.
- Clones and `osmates run` have no forwarded ports.
- An agent needs your answer each time it adds a forward.

## Reach a machine with ssh

```sh
osmates ssh dev
osmates ssh dev -- uname -a
osmates ssh dev --user other
```

Linux machines made from the supplied images are ready for SSH. macOS and Windows need one step first.

### Turn on Remote Login in macOS

On macOS 27 or later, create the machine with `vm create --remote-login`.

On an older guest, turn on Remote Login in **System Settings > General > Sharing**. Then [install the guest agent](macos.md#install-an-older-macos).

### Add OpenSSH Server to Windows

In Terminal on your Mac, replace `win` with the machine's name:

```sh
osmates vm exec win -- powershell -NoProfile -Command "Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0; Set-Service sshd -StartupType Automatic; Start-Service sshd; Set-NetFirewallRule -Name OpenSSH-Server-In-TCP -Profile Any"
```

This installs the server, starts it with Windows and opens its firewall rule on every network profile, including Public. The machine's key signs in administrator accounts only.

### Keys and host keys

Each machine gets its own key. The guest's host key is read once and pinned. A changed host key is refused until you pass `--renew-host-key`. Your `~/.ssh/known_hosts` stays unchanged.

Agent and X11 forwarding are off. Pass `--user` each time you need another account.

If a direct connection fails, `osmates ssh` connects through the guest agent and says so. This works behind a guest firewall or VPN, and when Local Network access is denied.

## Reach machines by name

Use a machine's name with `ssh`, `scp`, `rsync` or an editor.

1. Open **OSMates > Settings… > Command Line**.
2. Turn on **ssh by Name**.

In Terminal:

```sh
osmates ssh-config install
ssh dev
scp notes.txt dev:
```

`install` backs up `~/.ssh/config` to `~/.ssh/config.osmates-backup` and adds an `Include` line at the top. Each machine answers to `<name>` and `<name>.osmates`. If `<name>` clashes with your SSH configuration, localhost or this Mac, only `<name>.osmates` works.

`osmates ssh-config show` lists the names. If your configuration is read-only, the command prints the line to add yourself.

**Open in VS Code** needs ssh by Name. To remove what OSMates added, turn the switch off or run `osmates ssh-config uninstall`.
