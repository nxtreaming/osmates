# Choose an edition

OSMates comes as Free, Pro and Team. Free needs no account and runs two machines at once.

## Who needs which

| Edition | Who it's for | Machines at once |
|---|---|---|
| Free | Personal use, learning and teaching, unpaid open-source work, non-profits, public or non-profit schools | 2 |
| Pro | Work use, by one person on up to 3 Macs | Any number |
| Team | Work use in an organization, Pro for each named seat on up to 3 Macs | Any number |

Plans and prices are at https://osmates.com/pricing.

Free includes machines for Windows, Linux and macOS, snapshots, clones, shared folders, every network setting, agents with the command line and MCP, [remote connections](remote.md) and Time Machine backups.

## What Pro adds

- More than two machines at once. A third start waits with **Wait to Start**.
- **Start at Login**, which also starts machines again after a power failure.
- **Keep This Mac Awake While It Runs**.
- **Restart When Not Responding**.
- Updates finished without the app open.
- Recording export.
- [Credentials](credentials.md) that stay out of your machines.
- [Agent sandboxes](agent-sandbox.md).
- [Making templates](templates.md). Making machines from a template is in Free.
- [CI runners](ci-runners.md) for GitHub Actions and GitLab CI.
- [Pushing templates](registries.md) to a registry. Pulling one is in Free.
- A [test matrix](matrix.md), one script in clones of several machines with a JUnit report.
- [Agent trajectories](trajectories.md), one task in throwaway clones, packed for training.

Team gives each named seat everything in Pro.
Team also covers [settings your organization sets from its MDM](organization-policy.md), which apply in every edition.
Team also adds [audit export](audit-export.md), the audit trail each day in a folder your log collector reads.
Team also lists [your team's images](registries.md#make-a-machine-from-your-teams-image) when you make a machine.

## See your edition

1. Choose **OSMates > Settings…**.
2. Click **Account**.

The pane shows your edition, why your Mac runs it, and what Pro and Team add.

In Terminal:

```sh
osmates account
```

It shows the edition, how many machines can run at once, and the Pro and Team features. Add `--json` for a script.

To use your plan on this Mac, [sign in to your account](account.md).

## When a setting needs Pro

A setting that needs Pro is off and dimmed, with **Requires OSMates Pro.** under it. Click **See Plans** to compare editions.

A setting you turned on before stays on, and you can turn it off. Machines that run never stop because of your edition.

## After Pro's year of updates

Pro comes with a year of updates. Every release dated up to the end of that year keeps Pro for good.

OSMates doesn't install a later release by itself. **Settings > Updates** says one exists. Click **Install Anyway…** to install it. It runs as Free, and renewing doesn't change that. A renewal covers releases dated from the day you pay.

To renew, click **Manage Account** in **Settings > Account**. You can renew at any time. A renewal adds a year to the end of your current year, or starts on the day you pay if that year has ended. Every release dated up to the end of your first year runs as Pro. So does every release dated within a later year. A release dated between the end of a year and a renewal paid after it runs as Free.

On such a release, **Settings > Account** shows Free. It says the release came out between the end of your Pro updates and your renewal. Renewing again doesn't change that. Install a later release dated within your current year to run Pro.

Team has no year of updates. A seat covers every release while you hold it.

## Account sign-in

The app with account sign-in follows your edition on every version, beta versions included. Until you [sign in](account.md), it runs Free.

A copy that has no account sign-in runs everything before OSMates 1.0. From 1.0, it runs Free.

## Build from source

A build from source has no account sign-in. The MIT License lets you change it.

To share a rebuilt app, give it its own name and icon, as the [trademark policy](../legal/trademarks.md) explains. The official app from osmates.com comes under the [OSMates License Agreement](../legal/eula.md).
