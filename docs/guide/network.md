# Network, forwarded ports and SSH

Every machine gets a NAT network. Limit what it reaches, forward a port of your Mac to a guest, or reach a machine with ssh.

## Check a machine's network

Once the guest agent answers, OSMates checks that the guest:

- has an address;
- reaches the name servers of your Mac on its way to the internet;
- resolves names through its own;
- keeps the clock OSMates set.

`vm start --wait agent` and `vm info` print Network and Clock lines. When a check fails, the window says No Internet Connection. `osmates run` and `vm_run` add a line starting "Warning:", and run the command anyway.

On a host-only network the check stops at the address: Network says `host-only on <name>`, which isn't a warning.

## Put machines on a shared or host-only network

A machine that's shut down can move to a network that other machines join by name:

```sh
osmates vm set dev --network shared:lab
osmates vm set web --network host-only:private
```

- Machines on a shared network reach each other, your Mac and the internet.
- Machines on a host-only network reach each other and your Mac, not the internet.
- Machines on different networks don't reach each other.
- Windows, Linux and macOS machines join the same network.
- A name is one kind. A name another machine uses with the other kind is refused, and the refusal names those machines.
- `vm list` ends with the library's networks, the machines on each and whether it runs. `osmates status` lists the networks that run.
- When `osmatesd` restarts, machines on these networks lose their connection for a few seconds and get new addresses. A network whose machines all stopped starts again with the next one, maybe on other addresses.
- `--network nat` puts a machine back on its own NAT.

In the app, the Connection in the Network pane of a machine's Settings window does the same: Shared with the Mac, a Shared Network or a Host-Only Network, each by its Name. New Network… makes one, and refuses an empty name or one the other kind uses.

On a host-only network:

- Names don't resolve through your Mac: the network's DHCP gives no name server, and your Mac answers none there. Use addresses, or a name server of your own on the network.
- Host-only isn't a firewall. With the route its DHCP lease gives, a guest sends nothing off the network. A guest set to route through your Mac's address on it can: when your Mac forwards IP, it passes those packets on without NAT, and a destination with a route back to the network can answer. To stop that, set the machine's network access to Blocked or Allowed Destinations Only.
- Your Mac's services that listen on every address are reachable from the guest, at the Mac's address on that network.
- Windows puts a network it hasn't seen before in the Public profile by default, and its firewall rules apply by profile. Check the guest's profile with `Get-NetConnectionProfile` and the rules for it, as for OpenSSH Server below. Windows Update and activation need the internet.

## Limit what a machine reaches

A machine's network access is Open, Allowed Destinations Only or Blocked. New machines are Open. Set it under Network Access in the Network pane of the machine's Settings window, from the machine window's I/O > Network Access, or:

```sh
osmates vm egress dev --mode allowlist --allow example.com --allow preset:github
osmates vm egress dev --remove example.com
osmates vm egress dev --mode blocked
osmates vm egress dev
```

A rule is `[tcp |udp ]destination[:ports]`:

- `example.com` is that name; `*.example.com` the names under it.
- Without ports, a name allows TCP 80 and 443, and a `udp` name needs ports.
- An address range like `10.0.0.0/8` or `[2001:db8::/32]:443` allows every port unless you name some. It reaches other private addresses, never your Mac's.
- `tcp host:8080` is port 8080 of your Mac at any of its addresses but loopback.
- A range inside `127.0.0.0/8`, `::1` or `0.0.0.0/8` isn't a rule.
- `preset:packages`, `preset:github` and `preset:models` cover the package registries, GitHub, and the model APIs. The Network pane has a switch for each, Package Registries, GitHub and Model APIs, and says what each holds.

In the Network pane, + opens Add Destination, which takes a rule as you'd write it here and checks it as you type; Add stays off until OSMates can read it. Select rules and click -, or press Delete, to remove them.

Under an allowlist, a name it doesn't allow answers as if it didn't exist, and a connection elsewhere is refused at once. Answers that point an allowed name at a private address are dropped, and the log shows them as `rebinding`, unless a range allows that address. An answer naming your Mac is kept when the machine has a `host` rule, and its connections still need `host:<port>`. An answer naming loopback is always dropped. `vm create` and `vm clone` take `--egress` and `--allow`, and clones keep their source's access.

When a change applies:

- A shut-down machine takes it at its next start.
- Windows machines, and anything on a running machine that started limited, take it at once.
- Linux and macOS machines that started Open: Blocked turns the network off at once, and ssh and forwards keep working through the guest agent. Allowed Destinations Only asks first: "Restart “dev” to limit its network?", since its network is off until OSMates restarts it and programs in it quit. Restart does it now; Restart Later turns the network off and leaves the restart to you, with Machine > Restart or `osmates vm restart dev`. Until then the library and the machine's window say Network Off Until Restart. A restart from inside the guest doesn't count.

On Linux and macOS, a machine that starts limited sends every packet through OSMates. Between the guest and your Mac that's about a sixth of the usual speed, and downloads use more of your Mac's processor; the help tag of Network Access in the Network pane says so too. Set it back to Open and restart for full speed.

Windows machines, Linux machines on OSMates' own engine, and Linux and macOS machines on Virtualization.framework that started limited send their packets through OSMates, whatever their network access is now. What OSMates sees of them goes to two places.

`osmates vm logs dev --source egress` reads the machine's log, and `--follow` keeps reading. While the machine's packets go through OSMates and its access is limited, the log keeps what the machine reached and what was refused. Otherwise it keeps only the changes to its access and what the machine sent to your Mac's [loopback](#your-macs-loopback). The log is JSON Lines in `~/Library/Application Support/OSMates/Egress`. Once a day OSMates deletes the logs last written 14 days ago or more, a deleted machine's too, but never a running machine's. Read a deleted machine's log by its identifier.

In the machine's window, I/O > Network Access > Show Network Activity shows the run's recent names and connections, newest first, from memory rather than the log. It has them whenever the machine's packets go through OSMates, in Open too, where the Reason says "Network access is open". Each row has the Time, Destination, Port, Result (Allowed, Refused or Unknown) and Reason, and Show picks All or Refused. A Linux or macOS machine on Virtualization.framework that started Open sends its packets past OSMates, so the window says Traffic Not Shown until it starts limited. Allow…, on a refused row's context menu or with Return, shows the rule it would add, such as "Allow TCP 443 to api.example.com?", and adds it only when you click Allow. The rule applies while Network Access is Allowed Destinations Only. For a `host` row it adds that port of your Mac as `host:<port>`. A `rebinding` row has none: for your Mac's address write a `host:<port>` rule, for another private address a range. A `loopback` row has none either.

An agent can narrow a machine's access with `vm_egress`, and only you widen it.

## Your Mac's loopback

A machine whose packets go through OSMates never reaches a service that listens only on your Mac's loopback (`127.0.0.1`, `::1` or another address on `lo0`), in any mode, and no rule changes that. These are Windows machines, Linux machines on OSMates' own engine, and Linux and macOS machines on Virtualization.framework that started limited. Their datagrams to IPv6 multicast groups go nowhere, since macOS hands those to services on `::1` too; IPv4 discovery still works. The log shows what they sent to loopback as `loopback`, in Open too.

A Linux or macOS machine on Virtualization.framework that started Open sends its packets past OSMates, and macOS decides: it drops packets to `127.0.0.0/8`, but services on `::1` can receive the machine's datagrams and services on other loopback addresses its connections. `osmates vm info dev` says which applies. To close that for one run, start the machine Blocked and then set Open: it stays on OSMates' path until it stops.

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

When the file is read-only, as a configuration manager's can be, it gives you the line to add yourself. `uninstall` removes exactly what `install` added. The ssh by Name switch in Settings > Command Line does the same, and Turn On… in a machine's Overview takes you there. Open in VS Code needs it, since VS Code reaches a machine by its name.
