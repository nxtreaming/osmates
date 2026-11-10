# Connect clients and other Macs

Connect an HTTP client to OSMates on this Mac, or pair your Macs to use each other's machines. Both are off until you turn them on.

## Serve MCP over HTTP

Use this for a script, test harness or agent that connects over HTTP instead of starting `osmates mcp`.

### Turn it on

1. Choose **OSMates > Settings…** and open **Remote**.
2. Under **This Mac**, turn on **Serve MCP over HTTP on this Mac**.

In Terminal:

```sh
osmates remote set local on
osmates remote status
```

MCP is served at `http://127.0.0.1:7330/mcp`. Only programs on this Mac can reach it, and they need a token. Other computers and your machines can't connect.

To close it and end every client session, run `osmates remote set local off`.

### Make a token

1. In **Settings > Remote**, under **Tokens**, click **New Token…**.
2. Name it for the client.
3. Under **Tools**, choose **Read Only**, **Operator** or **Full**. See [Pick a profile](agents.md#pick-a-profile).
4. Optionally set an expiry, then click **Make Token**.
5. Click **Copy Token** and save it in the client's settings.

The token is shown once. It starts with `osm_` and works only on this Mac.

In Terminal:

```sh
osmates remote token create my-script --profile operator
osmates remote token create ci --days 30
```

The default profile is Operator. Without `--days`, a token lasts until you revoke it. `--days` takes 1 to 365. Give each client its own token.

### Point a client at it

In a client that supports Streamable HTTP, enter:

| Setting | Value |
|---|---|
| URL | `http://127.0.0.1:7330/mcp` |
| Header | `Authorization: Bearer <token>` |

A client that takes a JSON configuration can use:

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

The client gets the same [MCP tools](https://osmates.com/docs/mcp) as `osmates mcp`, limited by the token's profile. Before it uses a machine, you're asked on your Mac.

### Check or disconnect clients

```sh
osmates remote connections
osmates remote tokens
```

A session ends after 30 minutes without requests, when its token expires or is revoked, or when you turn Remote off. To disconnect a client now, revoke its token:

```sh
osmates remote token revoke my-script
```

## Pair your Macs

The Mac with the machines is the host. The other Mac connects to it, on the same network or through a VPN you run.

1. On the host, open **Settings… > Remote**. Under **This Network**, turn on **Let your other Macs connect**.
2. Under **Paired Macs**, click **Pair a Mac…**. The host waits five minutes.
3. On the other Mac, open **Settings > Remote** and click **Connect to a Mac…**.
4. Choose the host, or enter its name or address, then click **Connect**.
5. Type the six-digit code from the other Mac into the host's sheet and click **Pair**. You have five attempts.
6. On the other Mac, click **It Did** if the host names it as paired.

Allow local network access on both Macs when macOS asks. Without it, nearby Macs don't appear.

If the other Mac isn't listed, enter its name or address, such as `studio.local` or a VPN address like `100.64.0.2`.

Later connections don't need a code. If you close the sheet after clicking **Pair**, check **Paired Macs** on both Macs and [unpair](#unpair-a-mac) any you didn't intend.

### Pair from Terminal

This also works for a Mac without a screen. Both commands need an interactive terminal.

On the host:

```sh
osmates remote set network on
osmates remote pair
```

On the other Mac:

```sh
osmates remote pair --to studio.local
```

Enter the code at the host's prompt. `osmates remote devices` lists paired Macs and their keys.

## Use a paired Mac

Select the host under **Remote Macs** in the library sidebar. You see its machines, their states and any agents controlling them. The list is read-only, so open and drive machines on the host itself.

When an agent on the host asks you a question, it appears on every paired Mac that has OSMates open. Answer on whichever Mac you're using, including for a host without a screen.

To drive the host's machines from an agent, see [Drive another Mac's machines](agents.md#drive-another-macs-machines).

## Keep a host reachable

The host must be awake and logged in. After a restart, log in before connecting.

A running machine with **Keep This Mac Awake While It Runs** on keeps the host awake. See [Keep a machine running while you're away](power.md#keep-a-machine-running-while-youre-away).

## Restore access to this Mac's key

The pairing key is in your login keychain. If macOS needs your permission to use it, for example after a build from source, network listening stops. **Settings > Remote** shows why.

1. Click **Allow…** in **Settings > Remote**.
2. Click **Always Allow** in the Keychain dialog.

In Terminal, run `osmates remote key allow`. Your Macs stay paired.

If the key is missing, choose **New Device Key…** or run `osmates remote key new`. Every Mac must pair with the new key again.

## Unpair a Mac

In **Settings > Remote**, click **Unpair…** beside the Mac. In Terminal:

```sh
osmates remote unpair studio
```

On the host, this ends the Mac's connections and agent sessions and revokes its agents' permissions. On the other Mac, the host leaves **Remote Macs**. Pair again to reconnect.

## Use your machines from another device

Share your Mac's screen to see machine windows, or use ssh to run commands.

1. On the Mac running OSMates, open **System Settings > General > Sharing**.
2. Turn on **Screen Sharing**. Turn on **Remote Login** for ssh.
3. From another Mac, connect with Screen Sharing. From an iPhone, iPad or other computer, use a VNC app.
4. For commands, connect with `ssh` and run `osmates` there.

Screen Sharing shows your whole screen, machine windows included.

Your Mac must be awake and logged in. After a restart with FileVault on, it waits at the login screen. With Remote Login on, an Apple silicon Mac on macOS 26 or later can unlock FileVault over ssh. Then log in once through Screen Sharing.

## Limits

- MCP over HTTP can't open files on your Mac. Create machines from installation files, or import them, in the app or with `osmates mcp`.
- A paired host's machine can't be viewed or driven in a window on your Mac.
- Access from a browser on an iPhone or iPad isn't available yet.
- Access from other networks or cloud agents without your own VPN isn't available yet.

## If it doesn't work

- [MCP client can't connect to localhost](known-issues.md#mcp-client-cant-connect-to-localhost)
- [Mac isn't found when pairing](known-issues.md#mac-isnt-found-when-pairing)
- [Paired Mac is unreachable while asleep](known-issues.md#paired-mac-is-unreachable-while-asleep)
- [Keychain asks for the pairing key again](known-issues.md#keychain-asks-for-the-pairing-key-again)
