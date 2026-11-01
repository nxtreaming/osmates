# Network, forwarded ports and SSH

Every machine gets a NAT network. Forward a port of your Mac to a guest, or reach a machine with ssh.

## Check a machine's network

Once the guest agent answers, OSMates checks that the guest:

- has an address;
- reaches the name servers of your Mac on its way to the internet;
- resolves names through its own;
- keeps the clock OSMates set.

`vm start --wait agent` and `vm info` print Network and Clock lines. When a check fails, the window says No Internet Connection. `osmates run` and `vm_run` add a line starting "Warning:", and run the command anyway.

## Put machines on a shared network

A machine that's shut down can move to a network that other machines share:

```sh
osmates vm set dev --network shared:lab
```

Machines on a shared network reach each other. When `osmatesd` restarts, they lose their connection for a few seconds and get new addresses. `--network nat` puts a machine back on its own NAT.

## Start a machine whose network doesn't start

A machine's network starts within limits. Making a network and starting an interface get 8 seconds each, and Virtualization.framework's start gets 15.

When macOS's network sharing service doesn't answer, a machine stops instead of waiting. A Linux or macOS machine on NAT starts anyway, and warns that the guest has no address. `vm info`, the events, the library and the window say which step failed. They also say what the firewall reports and how your Mac reaches the internet, and when macOS changed since the machine last had its network, as after an update.

Start such a machine once without its network:

```sh
osmates vm start dev --no-network
```

Start Without Network in the library, or on the window's alert, does the same. Agents pass `network: false` to `vm_start`. [Known issues](known-issues.md#macos-network-sharing-service-stops-answering) says how to get the service back.

## Forward a port of your Mac

```sh
osmates vm set dev --forward 8080:80
osmates vm set dev --forward 15353:53/udp
osmates vm set dev --unforward 8080
```

`--forward 8080:80` makes `localhost:8080` on your Mac reach port 80 of the guest's own localhost. It works while the machine runs, and at its next starts.

- Each connection goes through the guest agent. A server that listens only on the guest's loopback is reached, with no firewall rule or guest address.
- `--forward 9000:[::1]:9000` names a guest address.
- Only your Mac reaches these ports, on 127.0.0.1 and ::1. Your network never does.
- Ports below 1024 are refused: macOS lets only root bind them on loopback.
- A Mac program that binds the same port later loses its localhost clients to the forward, until you remove it.
- `vm info` lists them. Clones and `osmates run` get none.
- An agent adds one only with your answer, each time.

## Reach a machine with ssh

```sh
osmates ssh dev
osmates ssh dev -- uname -a
osmates ssh dev --user other
```

`osmates ssh` uses a key of the machine's own, which OSMates makes and adds for the account. It pins the guest's host key at the first connection, read through the guest agent. A different key is refused until you pass `--renew-host-key`. Your `~/.ssh/known_hosts` stays as it is.

- Linux machines from the library always take it.
- macOS needs Remote Login: `vm create --remote-login` from macOS 27, or System Settings > General > Sharing before. Before macOS 27, it also needs the guest agent from `/Volumes/My Shared Files`.
- Windows needs OpenSSH Server, which OSMates doesn't install.

Agent and X11 forwarding are off. Another account needs its name each time.

When ssh can't connect directly, it goes through the guest agent and says so. That happens without an address, or behind the guest's firewall or a VPN. It also happens when Local Network is denied. macOS may ask once about Local Network for the app that runs ssh.

## Add OpenSSH Server to Windows

```sh
osmates vm exec win -- powershell -NoProfile -Command "Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0; Set-Service sshd -StartupType Automatic; Start-Service sshd; Set-NetFirewallRule -Name OpenSSH-Server-In-TCP -Profile Any"
```

The last command lets the server's firewall rule cover OSMates' network, which Windows counts as public. On Windows, the machine's key opens administrators' accounts only.

## Reach machines by name

```sh
osmates ssh-config install
osmates ssh-config show
ssh dev
scp notes.txt dev:
osmates ssh-config uninstall
```

`ssh-config install` puts a marked Include at the top of `~/.ssh/config`, after a backup in `~/.ssh/config.osmates-backup`. Then ssh, scp, rsync and editors reach a machine as `<name>` and `<name>.osmates`. A name your ssh configuration, localhost or this Mac already uses works as `<name>.osmates` only. `ssh-config show` says whether the Include is there, and each machine's names.

When the file is read-only, as a configuration manager's can be, it gives you the line to add yourself. `uninstall` removes exactly what `install` added. The ssh by Name switch in Settings > General does the same.
