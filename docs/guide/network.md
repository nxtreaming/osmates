# Connect and manage network access

Connect to a machine with SSH or forward a service to your Mac. You can also put machines on a named network and choose which destinations they may reach.

## Check a machine's network

New machines use their own NAT network. Once the guest agent answers, OSMates checks that the guest has an address, reaches the DNS servers used by your Mac, resolves names through its own DNS servers and keeps the clock OSMates set.

Check from Terminal:

```sh
osmates vm start dev --wait agent
osmates vm info dev
```

The Network and Clock lines show the results. A failed check shows No Internet Connection in the window. `osmates run` and `vm_run` print a Warning line but still run the command.

On a host-only network, OSMates checks only the address. `host-only on <name>` is a normal result, not a warning.

## Forward a port of your Mac

To reach a server in a machine at `localhost:8080` on your Mac, add a forward:

```sh
osmates vm set dev --forward 8080:80
```

This connects port 8080 on your Mac to port 80 on the guest's localhost. It works now and on later starts. The connection uses the guest agent, so it needs no guest address or firewall rule. Servers listening only on the guest's loopback work too.

Use `/udp` for UDP, or name a guest address explicitly:

```sh
osmates vm set dev --forward 15353:53/udp
osmates vm set dev --forward 9000:[::1]:9000
```

To list or remove forwards:

```sh
osmates vm info dev
osmates vm set dev --unforward 8080
```

Forwarded ports listen only on `127.0.0.1` and `::1` on your Mac. Other computers can't reach them. Ports below 1024 are refused because binding them on loopback requires root.

If another program binds the same port later, its localhost connections go to the forward until you remove it. Clones and `osmates run` have no forwarded ports. An agent needs your answer each time it adds one.

## Reach a machine with ssh

Run `osmates ssh` with the machine's name:

```sh
osmates ssh dev
osmates ssh dev -- uname -a
osmates ssh dev --user other
```

Linux machines created from the supplied images are ready for SSH. For other systems:

- macOS needs Remote Login. Use `vm create --remote-login` for macOS 27 or later. For older guests, turn it on in System Settings > General > Sharing and [install the guest agent](macos.md#install-an-older-macos).
- Windows needs OpenSSH Server. OSMates doesn't install it; follow [Add OpenSSH Server to Windows](#add-openssh-server-to-windows).

OSMates creates a key for each machine and adds it to the account. At the first connection, it reads and pins the guest's host key through the guest agent. A changed key is refused until you pass `--renew-host-key`. Your `~/.ssh/known_hosts` stays unchanged.

Agent and X11 forwarding are off. Pass `--user` each time you need another account.

If a direct connection fails, SSH connects through the guest agent and tells you. This works without an address, behind a guest firewall or VPN, or when Local Network access is denied. macOS may ask once for Local Network access for the app running SSH.

## Add OpenSSH Server to Windows

Run this from Terminal on your Mac, replacing `win` with the machine's name:

```sh
osmates vm exec win -- powershell -NoProfile -Command "Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0; Set-Service sshd -StartupType Automatic; Start-Service sshd; Set-NetFirewallRule -Name OpenSSH-Server-In-TCP -Profile Any"
```

It installs OpenSSH Server, starts it and makes it start automatically. The last command applies its firewall rule to every network profile, including the Public profile Windows uses for the new network.

On Windows, the machine's key opens administrator accounts only.

## Reach machines by name

1. Open OSMates > Settings… > Command Line.
2. Turn on ssh by Name. Turn On… beside Reach it by name with ssh in a machine's Overview opens this setting too.
3. Use the machine's name with SSH, SCP, rsync or an editor.

From Terminal:

```sh
osmates ssh-config install
osmates ssh-config show
ssh dev
scp notes.txt dev:
```

`install` backs up `~/.ssh/config` to `~/.ssh/config.osmates-backup`, then adds a marked Include at the top. Machines become reachable as `<name>` and `<name>.osmates`. If a name conflicts with your SSH configuration, localhost or this Mac, only `<name>.osmates` is used.

`show` lists each machine's names and whether the Include is installed. If the configuration is read-only, OSMates prints the line to add yourself.

Open in VS Code needs ssh by Name because the editor connects by machine name. To remove only what OSMates added, turn the switch off or run:

```sh
osmates ssh-config uninstall
```

## Put machines on a shared or host-only network

1. Shut down the machine.
2. Open Machine Settings… > Network.
3. Under Connection, choose a Shared Network or a Host-Only Network and its Name. Use New Network… to create one.
4. Start the machine. Choose the same network for machines that should reach each other.

From Terminal:

```sh
osmates vm set dev --network shared:lab
osmates vm set web --network host-only:private
```

| Connection | What machines can reach |
|---|---|
| Shared with the Mac (`nat`) | Your Mac and the internet, using the machine's own NAT network |
| Shared Network (`shared:<name>`) | Other machines on that network, your Mac and the internet |
| Host-Only Network (`host-only:<name>`) | Other machines on that network and your Mac |

Windows, Linux and macOS machines can join the same network. Machines on different networks can't reach each other. Names can't be empty or used for both shared and host-only networks. A conflict tells you which machines use the name.

`osmates vm list` lists the library's networks, their machines and whether they're running. `osmates status` lists running networks. Use `--network nat` to return a machine to its own NAT network.

When `osmatesd` restarts, named networks disconnect for a few seconds and machines get new addresses. A network stops when all its machines stop. Its next start may use different addresses.

### Use a host-only network

Use IP addresses or your own DNS server. DHCP supplies no DNS server on a host-only network, and your Mac doesn't answer DNS there.

Host-only networking isn't a firewall. The route given by DHCP keeps traffic on the network. A guest can instead route through your Mac if IP forwarding is on. Those packets leave without NAT, and a destination with a return route can answer. To prevent that, use Blocked or Allowed Destinations Only under Network Access.

Services on your Mac that listen on every address are reachable at its address on the host-only network.

Windows normally assigns a new network the Public profile. Check it with `Get-NetConnectionProfile` and check firewall rules for that profile. Windows Update and activation need internet access.

## Limit what a machine reaches

1. Open Machine Settings… > Network > Network Access. In a machine's window, use I/O > Network Access.
2. Choose Open, Allowed Destinations Only or Blocked. New machines start Open.
3. For Allowed Destinations Only, add destinations with +. Add Destination checks each rule as you type and makes Add available when it's valid.
4. To remove rules, select them and click - or press Delete.

From Terminal:

```sh
osmates vm egress dev --mode allowlist --allow example.com --allow preset:github
osmates vm egress dev --remove example.com
osmates vm egress dev --mode blocked
osmates vm egress dev
```

An agent can narrow access with `vm_egress`. Only you can widen it. `vm create` and `vm clone` accept `--egress` and `--allow`; clones keep the source's access unless you change it. A clone made with the `agent-sandbox` preset is never open; see [Give an agent a sandbox](agents.md#give-an-agent-a-sandbox).

### Add destination rules

Write a rule as `[tcp |udp ]destination[:ports]`.

| Rule | What it allows |
|---|---|
| `example.com` | That name on TCP ports 80 and 443 |
| `*.example.com` | Names below that domain on TCP ports 80 and 443 |
| `udp example.com:53` | That name on UDP port 53; UDP names need explicit ports |
| `10.0.0.0/8` | That address range on every port, except addresses of your Mac |
| `[2001:db8::/32]:443` | That IPv6 range on port 443, except addresses of your Mac |
| `tcp host:8080` | Port 8080 on your Mac, except loopback addresses |
| `preset:packages` | Package registries |
| `preset:github` | GitHub |
| `preset:models` | Model APIs |

The Network pane also has Package Registries, GitHub and Model APIs switches, with the destinations in each preset. Address ranges allow every port unless you specify ports. Ranges within `127.0.0.0/8`, `::1` or `0.0.0.0/8` aren't accepted.

An unlisted name answers as if it doesn't exist. Other unlisted connections are refused immediately.

DNS answers that point an allowed name to a private address are dropped and logged as `rebinding`, unless a range permits that address. An answer pointing to your Mac is kept if there's a `host` rule, but connections still need the matching `host:<port>`. Loopback answers are always dropped.

### Apply a network change

Stopped machines use the new setting at their next start. Windows machines apply changes immediately. So do running machines that started with limited access.

On Linux and macOS machines that started Open, Blocked disconnects the network immediately. SSH and forwarded ports keep working through the guest agent.

Switching those machines to Allowed Destinations Only asks whether to restart:

1. Choose Restart to shut down the guest's programs and restart now.
2. Or choose Restart Later. The network stays off, with Network Off Until Restart in the library and window.
3. When ready, choose Machine > Restart or run `osmates vm restart dev`.

Restarting from inside the guest doesn't apply the change.

On Linux and macOS, limited access sends every packet through OSMates. Transfers between guest and Mac run at about a sixth of the usual speed, and downloads use more CPU on your Mac. Network Access's help text explains this too. Set access to Open and restart for full speed.

## Review network activity

Open I/O > Network Access > Show Network Activity in the machine's window. It shows recent names and connections for the current run, newest first.

Each row gives Time, Destination, Port, Result and Reason. Result is Allowed, Refused or Unknown. Set Show to All or Refused.

Traffic appears when packets pass through OSMates:

- Windows machines;
- Linux machines using OSMates' own engine;
- Linux and macOS machines using Apple's Virtualization framework that started with limited access.

These machines show traffic even after access changes to Open. Reason then says Network access is open. A Linux or macOS machine using Apple's Virtualization framework that started Open says Traffic Not Shown.

To allow a refused destination:

1. Control-click its row and choose Allow…, or select it and press Return.
2. Review the proposed rule, such as Allow TCP 443 to api.example.com?.
3. Click Allow. The rule applies while access is Allowed Destinations Only.

A `host` row adds `host:<port>`. A `rebinding` row offers no rule: write a `host:<port>` rule for your Mac or an address range for another private address. A `loopback` row offers no rule either.

### Read the network log

```sh
osmates vm logs dev --source egress
osmates vm logs dev --source egress --follow
```

When traffic passes through OSMates and access is limited, the log records allowed and refused traffic. Otherwise it records access changes and traffic to [loopback](#check-access-to-loopback-services) only.

Logs use JSON Lines in `~/Library/Application Support/OSMates/Egress`. Once a day, OSMates deletes logs last written at least 14 days ago, including deleted machines' logs. It never deletes a running machine's log. Use a deleted machine's ID to read its log.

Network Activity reads recent traffic from memory, not these log files.

## Check access to loopback services

For machines whose packets pass through OSMates, services listening only on loopback on your Mac are unreachable in every mode. This includes `127.0.0.1`, `::1` and other addresses on `lo0`. No rule changes that. The log records these attempts as `loopback`, even with Open access.

Those machines also can't send datagrams to IPv6 multicast groups because macOS delivers them to services on `::1`. IPv4 discovery still works.

Linux and macOS machines using Apple's Virtualization framework that started Open bypass this filtering. macOS drops their packets to `127.0.0.0/8`, but services on `::1` can receive datagrams. Services on other loopback addresses can receive connections.

Run `osmates vm info dev` to see which behavior applies. To block loopback access for one run, start the machine Blocked, then change it to Open. Its traffic keeps passing through OSMates until it stops.

## Use a connection with an MTU below 1500

Machines send packets of up to 1500 bytes. Some connections carry less, such as PPPoE at 1492. When your Mac's route to a server has a smaller MTU, OSMates keeps TCP connections of machines whose packets pass through it within that size. It lowers the segment size each side offers as the connection opens, as routers do for PPPoE.

This applies to:

- Windows machines;
- Linux machines using OSMates' own engine;
- Linux and macOS machines using Apple's Virtualization framework that started with limited access.

Other machines bypass OSMates. See [known issues](known-issues.md#complete-connections-when-your-macs-mtu-is-below-1500) for what to do there.

## Start a machine whose network doesn't start

If macOS's network sharing service doesn't answer, OSMates stops the start instead of waiting indefinitely. Network creation and interface startup each get 8 seconds; startup through Apple's Virtualization framework gets 15 seconds.

A Linux or macOS machine on NAT starts anyway and warns that it has no address. The library, machine window, events and `vm info` explain the failed step. They also report the firewall status, the route to the internet and any macOS change since networking last worked.

To start once without a network, choose Start Without Network in the library or window's alert. From Terminal:

```sh
osmates vm start dev --no-network
```

Agents pass `network: false` to `vm_start`. See [known issues](known-issues.md#restore-a-machines-network-after-macos-stops-answering) for restoring the service.
