# Connect clients and other Macs

Connect an HTTP client to OSMates on this Mac, or pair your Macs to use each other's machines. Both options are free and start turned off.

## Turn it on

For an MCP client running on this Mac:

1. Choose OSMates > Settings… and open Remote.
2. Under This Mac, turn on Serve MCP over HTTP on this Mac.
3. Copy the URL, then [make a token](#make-a-token) for the client.

From Terminal:

```sh
osmates remote set local on
osmates remote status
```

This serves MCP at `http://127.0.0.1:7330/mcp`. It suits a script, test harness or agent that connects over HTTP instead of starting `osmates mcp`.

Only programs on this Mac can reach it, through `127.0.0.1` or `localhost`. OSMates rejects other host names and browser-page origins. Other computers and your virtual machines can't connect. A program running as your account still needs a token.

To close the listener and end all its client sessions:

```sh
osmates remote set local off
```

Ending a session releases any machine it was controlling.

## Make a token

1. In Settings > Remote, under Tokens, click New Token….
2. Name it for the client that will use it.
3. Choose Read Only, Operator or Full under Tools. See [Pick a profile](agents.md#pick-a-profile).
4. Set an expiry if wanted, then click Make Token.
5. Use Copy Token or Copy Header and save it in the client's settings now.

OSMates shows the token once. It keeps only a hash and can't show the token again. Tokens start with `osm_`, followed by 52 letters and digits, and work only on the Mac that made them.

From Terminal:

```sh
osmates remote token create my-script --profile operator
osmates remote token create ci --days 30
```

The default profile is Operator. Without an expiry, a token lasts until you revoke it. `--days` accepts 1 to 365 days.

Give each client its own token. See [Check or disconnect clients](#check-or-disconnect-clients) for how tokens and sessions work together.

## Point a client at it

Enter these values in a client that supports Streamable HTTP:

| Setting | Value |
|---|---|
| URL | `http://127.0.0.1:7330/mcp` |
| Header | `Authorization: Bearer <token>` |

Replace `<token>` with the token you copied. A client that accepts a JSON server configuration may use:

```json
{
  "mcpServers": {
    "osmates": {
      "type": "http",
      "url": "http://127.0.0.1:7330/mcp",
      "headers": { "Authorization": "Bearer <token>" }
    }
  }
}
```

An SDK's Streamable HTTP client uses the same URL and header. OSMates supports MCP 2026-07-28 and versions from 2025-03-26 through 2025-11-25 over HTTP.

HTTP clients get the same [MCP tools and profiles](../reference/mcp.json) as `osmates mcp`, limited by the token's profile. Before a client uses a machine, OSMates asks you on your Mac. One session controls the machine while driving it.

Permissions and Activity in the library identify the client by its token name, alongside the name the client reports.

An HTTP client can't open files on your Mac. Create machines from installation media or import machines through the app or local `osmates mcp`.

## Check or disconnect clients

List current sessions and tokens:

```sh
osmates remote connections
osmates remote tokens
```

For MCP 2026-07-28, all requests using one token share a session, including machine control and Undo Agent Session. Earlier versions create a session for each `initialize` request.

A session ends after 30 minutes without requests, when its token expires or is revoked, or when you turn Remote off. Revoke a token to disconnect its clients immediately:

```sh
osmates remote token revoke my-script
```

Those clients need a new token to reconnect.

While requests arrive, a Mac connected to power stays awake. Once requests stop, it can sleep. See [Keep a host reachable](#keep-a-host-reachable) for unattended access.

## Pair your Macs

Pairing connects your Macs on the same network or through a VPN you run yourself. The Mac with the machines is the host. The other Mac connects to it.

1. On the host, open OSMates > Settings… > Remote. Under This Network, turn on Let your other Macs connect. Under Paired Macs, click Pair a Mac…. It waits five minutes.
2. On the other Mac, open Settings > Remote and click Connect to a Mac…. Choose the host from nearby Macs, or enter its name or address, then click Connect.
3. Type the six-digit code shown on the other Mac into the host's pairing sheet. Click Pair. You have five attempts if the code is wrong.
4. Check that the host says it paired with the other Mac by name. On the other Mac, click It Did or It Didn't to match that result.

You can enter a name such as `studio.local`, a local network address or a VPN address such as `100.64.0.2` or `[fd7a:115c:a1e0::2]`.

When macOS asks to let OSMates find and connect to local network devices, allow it on both Macs. Without that permission, nearby Macs don't appear and only an address routed through your VPN can connect.

Each Mac keeps the other's key, so later connections don't need a code. A different key can't take its place. Compare the first digits of the keys beside the pairing code or in Settings > Remote if needed.

Closing a pairing sheet ends pairing and ignores later answers. It can't undo a code the host already accepted. If you close after clicking Pair, check Paired Macs on both computers and [unpair](#unpair-a-mac) any unintended connection.

### Pair from Terminal

On the host:

```sh
osmates remote set network on
osmates remote pair
```

On the other Mac:

```sh
osmates remote pair --to studio.local
```

Enter the displayed code at the host's prompt. Then confirm on the other Mac that the host reported success. Both commands need an interactive terminal. This also works for a Mac without a screen.

`osmates remote devices` lists Macs that can connect to this one and hosts this Mac can reach, with their keys.

## Use a paired Mac

Select a host under Remote Macs in the library sidebar. Its list shows machines, their states and any agents controlling them. If the host can't be reached, the library says so and keeps the last information it received.

The list is read-only. Open and drive machine windows on the host itself.

When an agent on the host asks a question, it appears on every paired Mac where OSMates is open:

- The Agent Question window names the host.
- A notification opens that question even if the library is closed. Don't Allow also works from the notification.
- Permissions lists it under Waiting for You, after local questions. The [menu bar](app.md#use-the-menu-bar) counts it too.

Answer on the Mac you're using. The host records which Mac answered. This lets you answer for a host without a screen. Questions that no longer exist on the host disappear when the Macs reconnect.

## Drive another Mac's machines from an agent

After pairing, follow [Drive another Mac's machines](agents.md#drive-another-macs-machines) to register the host with your agent.

## Keep a host reachable

The host must be awake, logged in and running OSMates' background service. After a restart, log in before connecting. Logging out or sleeping makes it unreachable.

Use [Keep This Mac Awake While It Runs](app.md#keep-a-machine-running-while-youre-away) on a running machine if you need the host to stay available.

This Network listens on port 7331 on every network connected to your Mac. It advertises `_osmates._tcp` on the local network using your Mac's network name. Only paired Macs pass its encrypted handshake. New Macs can show a pairing code only while Pair a Mac… is open.

Virtual machines can't reach this listener. OSMates closes their connections before replying, regardless of the destination address. Your own VPN can connect a paired Mac from another location.

### Restore access to this Mac's key

The device key is in your login keychain. Locking that keychain stops This Network until you unlock it.

If Keychain needs permission to use the key, for example after a build from source, OSMates stops network listening and connections to paired hosts. It doesn't wait for a hidden dialog. Settings > Remote explains the problem even when This Network is off. `osmates remote status --json` reports it in `deviceKey`.

1. Click Allow… in Settings > Remote.
2. Click Always Allow in the Keychain dialog.

The same key works again and your Macs stay paired. From Terminal, use `osmates remote key allow`.

If you clicked Deny, choose Allow… to answer again. If the key is missing or you want to replace it, choose New Device Key… or run `osmates remote key new`. The command asks first; `--yes` skips that question. Every Mac must pair with this new key again.

## Unpair a Mac

In Settings > Remote, click Unpair… beside the Mac under Paired Macs. Or run:

```sh
osmates remote unpair studio
```

On the host, this ends the Mac's connections and agent sessions, releases machine control and revokes its agents' permissions. On the connecting Mac, it removes the host from Remote Macs. Pair again to reconnect.

## Check what remote access supports

This beta supports local HTTP clients, paired Mac machine lists, remote questions and agents driving a paired host's machines.

Viewing and driving a remote machine in its own window isn't available yet. Neither is browser access from an iPhone or iPad with passkeys and notifications over your VPN.

An OSMates relay address for access from other networks or cloud agents isn't available yet.
