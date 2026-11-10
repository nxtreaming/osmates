# Check and change a machine's network

A new machine gets its own NAT network. It reaches your Mac and the internet, and nothing else reaches it. Check that it works, or put machines on a network together.

## Check a machine's network

Once the guest agent answers, the machine is checked for an address, DNS and the right clock.

In Terminal:

```sh
osmates vm start dev --wait agent
osmates vm info dev
```

The **Network** and **Clock** lines show the result. If a check fails, the machine window shows **No Internet Connection**. `osmates run` prints a warning and still runs the command.

On a host-only network, only the address is checked. `host-only on <name>` is a normal result.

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

### Host-only networks

A host-only network has no DNS server. Use IP addresses, or run your own DNS.

It isn't a firewall. A guest with IP forwarding on can still route packets through your Mac. To prevent that, set [Network Access](egress.md#limit-what-a-machine-reaches) to **Blocked** or **Allowed Destinations Only**.

Services on your Mac that listen on every address are reachable on its host-only address.

Windows gives a new network the Public profile. Check its firewall rules with `Get-NetConnectionProfile`. Windows Update and activation need internet access.

## Start a machine whose network doesn't start

If macOS network sharing doesn't answer within about 8 seconds, the start stops. A Linux or macOS machine on NAT starts anyway and warns that it has no address.

The library, the machine window and `osmates vm info` name the step that failed. To start once without a network, click **Start Without Network** in the alert.

In Terminal:

```sh
osmates vm start dev --no-network
```

To restore network sharing, see [Machine has no network after macOS stops sharing it](known-issues.md#machine-has-no-network-after-macos-stops-sharing-it). Agents pass `network: false` to [`vm_start`](https://osmates.com/docs/mcp/vm_start).

## If it doesn't work

- Connections stall on a Mac with a small MTU: [Connections stall when your Mac's MTU is below 1500](known-issues.md#connections-stall-when-your-macs-mtu-is-below-1500).
- No connection while your Mac uses a VPN: [Machine has no connection while your Mac uses a VPN](known-issues.md#machine-has-no-connection-while-your-mac-uses-a-vpn).
