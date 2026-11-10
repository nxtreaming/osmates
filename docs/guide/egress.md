# Limit what a machine reaches

Choose which destinations a machine may connect to. New machines are **Open**. Agents can narrow access, but only you can widen it.

## Limit what a machine reaches

1. Open **Machine Settings… > Network > Network Access**. In a machine window, choose **I/O > Network Access**.
2. Choose a mode.
3. For **Allowed Destinations Only**, click **+** to add destinations.

| Mode | Effect |
|---|---|
| Open | Everything is reachable |
| Allowed Destinations Only | Only your rules are reachable |
| Blocked | Nothing is reachable |

The pane also has **Package Registries**, **GitHub** and **Model APIs** switches for common destinations.

In Terminal:

```sh
osmates vm egress dev --mode allowlist --allow example.com --allow preset:github
osmates vm egress dev --remove example.com
osmates vm egress dev --mode blocked
osmates vm egress dev
```

`vm create` and `vm clone` take `--egress` and `--allow`. A clone keeps its source's access. A clone made with the `agent-sandbox` preset is never open: see [Give an agent a sandbox](agent-sandbox.md). Agents narrow access with `vm_egress`.

## Add destination rules

A rule is `[tcp |udp ]destination[:ports]`. **Add** turns on once the rule is valid.

| Rule | Allows |
|---|---|
| `example.com` | That name on TCP 80 and 443 |
| `*.example.com` | Names below that domain on TCP 80 and 443 |
| `udp example.com:53` | That name on UDP 53. UDP rules need ports |
| `10.0.0.0/8` | That range on every port, except your Mac's addresses |
| `[2001:db8::/32]:443` | That IPv6 range on port 443 |
| `tcp host:8080` | Port 8080 on your Mac, except loopback |
| `preset:packages` | Package registries |
| `preset:github` | GitHub |
| `preset:models` | Model APIs |

Ranges inside `127.0.0.0/8`, `::1` or `0.0.0.0/8` aren't accepted.

An unlisted name looks as if it doesn't exist. Any other unlisted connection is refused at once.

If an allowed name resolves to a private address, the answer is dropped and logged as `rebinding`. Add an address range for it.

An answer that points to your Mac is kept only when a `host` rule exists. The connection still needs `host:<port>`.

## Apply a network change

A stopped machine uses the new mode at its next start. Windows machines apply a change at once. So do machines that started with limited access.

A Linux or macOS machine that started **Open** needs more:

- **Blocked** cuts the network at once. SSH and forwarded ports keep working through the guest agent.
- **Allowed Destinations Only** asks whether to restart. Click **Restart** to apply now. Click **Restart Later** to leave the network off, shown as **Network Off Until Restart**, then choose **Machine > Restart** or run `osmates vm restart dev`.

Restarting from inside the guest doesn't apply the change.

On Linux and macOS, limited access slows transfers to about a sixth of normal speed. Set access to **Open** and restart for full speed.

## Review network activity

In the machine window, choose **I/O > Network Access > Show Network Activity**. It lists recent connections for the current run, newest first, with **Time**, **Destination**, **Port**, **Result** and **Reason**. Set **Show** to **All** or **Refused**.

Windows machines, Linux machines on OSMates' own engine, and machines that started with limited access show activity. A Linux or macOS machine that started **Open** shows **Traffic Not Shown**.

To allow a refused destination:

1. Control-click its row and choose **Allow…**.
2. Check the proposed rule.
3. Click **Allow**. It applies while the mode is **Allowed Destinations Only**.

`rebinding` and `loopback` rows offer no rule.

In Terminal:

```sh
osmates vm logs dev --source egress
osmates vm logs dev --source egress --follow
```

With limited access, the log records allowed and refused traffic. Otherwise it records only access changes and loopback attempts. Files are JSON Lines in `~/Library/Application Support/OSMates/Egress`. Logs older than 14 days are deleted, except a running machine's.

A [recording](agent-history.md#record-what-agents-do) of an agent's session keeps a copy of the lines written during it.

## Services on your Mac's loopback

A machine can't reach services on your Mac that listen only on `127.0.0.1` or `::1`. No rule changes that, in any mode. The log records the attempts as `loopback`.

Such machines also can't send to IPv6 multicast groups. IPv4 discovery works.

Linux and macOS machines that started **Open** on Apple's Virtualization framework are the exception. Their packets to `127.0.0.0/8` are dropped, but services on `::1` can receive datagrams.

Run `osmates vm info dev` to see which case applies. To block loopback for one run, start the machine **Blocked**, then switch it to **Open**.
