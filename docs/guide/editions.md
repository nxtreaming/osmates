# Choose an edition

OSMates comes as Free, Pro and Team. Free needs no account and runs two machines at once.

## Who needs which

| Edition | Who it's for | Machines at once |
|---|---|---|
| Free | Personal use, learning and teaching, unpaid open-source work, non-profits, public or non-profit schools | 2 |
| Pro | Work use, by one person on up to 3 Macs | Any number |
| Team | Work use in an organization, Pro for each named seat | Any number |

Plans and prices are at https://osmates.com/pricing.

## What Free includes

Free runs Windows, Linux and macOS machines with snapshots, clones, shared folders and every network setting, including the allowlist. Agents get the command line, MCP and every tool. Remote's direct connections and Time Machine backups are in Free too.

## What Pro adds

- More than two machines at once.
- **Start at Login**, which also starts machines again after a power failure.
- **Keep This Mac Awake While It Runs**.
- **Restart When Not Responding**.
- Updates finished without the app open.
- Recording export.
- [Credentials](credentials.md) that stay out of your machines.
- Agent sandboxes.

Team gives each named seat everything in Pro.

## See your edition

1. Choose **OSMates > Settings…**.
2. Click **Account**.

The pane shows your edition, why your Mac runs it, and what Pro adds.

In Terminal:

```sh
osmates account
```

## When a setting needs Pro

A setting that needs Pro is off and dimmed, with **Requires OSMates Pro.** under it. Click **See Plans** to compare editions.

A setting you turned on before stays on, and you can always turn it off. Machines that run never stop because of your edition.

On Free, a third machine's start offers **Wait to Start**. It starts once one of the two stops.

## After Pro's year of updates

Pro comes with a year of updates. Every release dated within that year keeps Pro for good.

OSMates doesn't install a later release by itself. **Settings > Updates** says one exists. Click **Install Anyway…** to install it. It runs as Free until you renew the updates.

## During the beta

Every beta build runs everything, with no account. Nothing is sold during the beta.

## Build from source

A build from source runs Free and needs no account. The MIT License lets you change it.

To share a rebuilt app, give it its own name and icon, as the [trademark policy](../legal/trademarks.md) explains. The official app from osmates.com comes under the [OSMates License Agreement](../legal/eula.md).
