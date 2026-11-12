# Connect cloud MCP clients

Add OSMates as a connector in an MCP client that runs on the web, such as Claude or ChatGPT. The client reaches this Mac through your own Tailscale Funnel, and you allow it twice: with your passkey, then on this Mac.

## Before you start

- The tailnet browser is on and serving, with a passkey added. See [Open this Mac from a browser in your tailnet](remote.md#open-this-mac-from-a-browser-in-your-tailnet).
- You sign in from a device in your tailnet, such as your phone.
- Port 8443 of this Mac's tailnet name serves nothing else.

## Turn on Funnel in Tailscale

1. Open Tailscale's admin console and choose **Access controls**.
2. Add the `funnel` attribute for this Mac under `nodeAttrs`, then save.

For example, for every member's devices:

```json
"nodeAttrs": [
  { "target": ["autogroup:member"], "attr": ["funnel"] }
]
```

## Turn on Cloud Clients

1. Choose **OSMates > Settings…** and open **Remote**.
2. Under **Cloud Clients**, turn on **Let cloud clients connect**.
3. Wait until **Status** says **Serving**.
4. Click **Copy** beside **Connector URL**.

In Terminal:

```sh
osmates remote set cloud-clients on
osmates remote status
```

The URL looks like `https://studio.tail1234.ts.net:8443/mcp`. Anyone on the internet can reach it, and only clients you allow get in.

## Add OSMates as a connector

1. In the client, add a custom connector and paste the connector URL.
2. Click the client's **Connect**. It opens this Mac's tailnet page.
3. Sign in with your passkey.
4. Check the client's name and where its codes go. Choose a **Profile**, then click **Continue**.
5. On this Mac, OSMates shows the same request. Click **Allow**.

The client lists OSMates' tools. Ask it to list your machines to check. Before it uses a machine, you're asked on your Mac, as for any agent. See [Pick a profile](agents.md#pick-a-profile) for the tools each choice gets.

## Revoke a client

In **Settings > Remote**, under **Cloud Clients**, click **Revoke…** beside the client.

In Terminal:

```sh
osmates remote clients
osmates remote clients revoke <client>
```

Its sessions end and its access stops at once. To connect it again, add the connector again.

## Turn Cloud Clients off

Turn off **Let cloud clients connect**. In Terminal, run `osmates remote set cloud-clients off`.

OSMates removes the funnel it added on port 8443. A funnel you set up yourself stays.

## Limits

- Turning off the tailnet browser turns Cloud Clients off too.
- A client that doesn't connect for 30 days signs in again.
- You can allow up to 32 clients. To allow another, revoke one.
- A new tailnet name for this Mac ends every client's access. Add the connectors again.
- This Mac must be awake and logged in.

## If it doesn't work

- **Status says to allow Funnel for this Mac.** Add the `funnel` attribute, as in [Turn on Funnel in Tailscale](#turn-on-funnel-in-tailscale). OSMates tries again within a minute.
- **Status says port 8443 already serves something.** Turn that off in Tailscale, then turn Cloud Clients off and on.
- **The client's sign-in page doesn't open.** Open it on a device in your tailnet.
