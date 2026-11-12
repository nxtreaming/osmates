# Check and change a machine's network

A new machine gets its own NAT network. It reaches your Mac and the internet, and nothing else reaches it. It uses IPv6 too when your Mac has it. When your Mac's VPN turns on or off, the machine follows within 30 seconds. Check that it works, or put machines on a network together.

## Check a machine's network

Once the guest agent answers, the machine is checked for an address, DNS and the right clock.

In Terminal:

```sh
osmates vm start dev --wait agent
osmates vm info dev
```

The **Network** and **Clock** lines show the result. If a check fails, the machine window shows **No Internet Connection**. `osmates run` prints a warning and still runs the command.

On a host-only network, only the address is checked. `host-only on <name>` is a normal result.

## Reach names your Mac's VPN knows

A Linux machine on NAT or a shared network asks your Mac for each name. Names your VPN's DNS knows work in the machine, as on your Mac. So do short names under your Mac's search domains.

In Terminal:

```sh
osmates vm exec dev -- getent hosts intranet.corp.example
```

This starts once the guest agent runs. The machine needs systemd-resolved, as Debian, Ubuntu and Fedora have. Without it, the machine uses the DNS servers its network gives.

With [Network Access](egress.md#limit-what-a-machine-reaches) set to **Allowed Destinations Only** or **Blocked**, the machine gets only the names its access allows.

## Put machines on a shared or host-only network

1. Shut down the machine.
2. Open **Machine Settings… > Network**.
3. Under **Connection**, choose **Shared Network** or **Host-Only Network** and pick a name. Click **New Network…** to make one.
4. Start the machine. Give machines that should reach each other the same network.

In Terminal:

```sh
osmates vm set dev --network shared:lab
osmates vm set web --network host-only:private
osmates vm set dev --network nat
```

The last command puts the machine back on its own NAT network.

| Connection | Reaches |
|---|---|
| Shared with the Mac (`nat`) | Your Mac and the internet |
| Shared Network (`shared:<name>`) | Other machines on the network, your Mac and the internet |
| Host-Only Network (`host-only:<name>`) | Other machines on the network and your Mac |

Machines of any system can share a network. Machines on different networks can't reach each other. A name can't be both shared and host-only.

`osmates vm list` shows each network and its machines. A network stops when all its machines stop. Its addresses may change at the next start.

### Give a machine a fixed address

A machine on a shared or host-only network can keep one IPv4 address at every start.

1. Shut down the machine and the other machines on the network.
2. In Terminal, set the network and the address.
3. Start the machine.

```sh
osmates vm set dev --network host-only:lab --address 10.77.0.10
```

`osmates vm info dev` shows the fixed address. To remove it, run `osmates vm set` again with `--network` and no `--address`.

The first fixed address on a network sets its subnet, here 10.77.0.0/24. Other fixed addresses on that network must be in it, from .2 to .254. Use an address in 10.0.0.0/8, 172.16.0.0/12 or 192.168.0.0/16. A subnet your Mac already reaches, such as your Wi-Fi network's or a VPN's, is refused.

Two machines can't share an address. A new address is refused while other machines run on the network. Clones get an address of their own.

### Host-only networks

A host-only network has no DNS server. Use IP addresses, or run your own DNS.

It isn't a firewall. A guest with IP forwarding on can still route packets through your Mac. To prevent that, set [Network Access](egress.md#limit-what-a-machine-reaches) to **Blocked** or **Allowed Destinations Only**.

Services on your Mac that listen on every address are reachable on its host-only address.

Windows gives a new network the Public profile. Check its firewall rules with `Get-NetConnectionProfile`. Windows Update and activation need internet access.

## Start a machine whose network doesn't start

If macOS network sharing doesn't answer within about 8 seconds, the start stops.

The library, the machine window and `osmates vm info` name the step that failed. To start once without a network, click **Start Without Network** in the alert.

In Terminal:

```sh
osmates vm start dev --no-network
```

To restore network sharing, see [Machine has no network after macOS stops sharing it](known-issues.md#machine-has-no-network-after-macos-stops-sharing-it). Agents pass `network: false` to [`vm_start`](https://osmates.com/docs/mcp/vm_start).

## If it doesn't work

- Connections stall on a Mac with a small MTU: [Connections stall when your Mac's MTU is below 1500](known-issues.md#connections-stall-when-your-macs-mtu-is-below-1500).
- No connection on a shared network after you turn on a VPN: [Shared network has no connection after a VPN turns on or off](known-issues.md#shared-network-has-no-connection-after-a-vpn-turns-on-or-off).
