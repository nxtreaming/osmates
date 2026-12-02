# Choose an edition

Free, Pro, and Team differ in who may use them and what they unlock, and only Pro and Team need an account.

## Who needs which

| Edition | Who it's for | Machines at once |
|---|---|---|
| Free | Personal use, learning and teaching, unpaid open-source work, non-profits, public or non-profit schools | 2 |
| Pro | Work use, by one person on up to 3 Macs | Any number |
| Team | Work use in an organization, with Pro for each named seat on up to 3 Macs | Any number |

Prices are at https://osmates.com/pricing. Free runs every system, with snapshots, clones, shared folders, networks, [remote connections](remote.md), and agents over the command line and MCP.

## What Pro adds

- More than two machines at once. In Free, a third machine can wait for one to stop.
- Start at Login, which also starts machines again after a power failure.
- Keep This Mac Awake While It Runs.
- Restart When Not Responding.
- [Updates finished from Terminal](update.md), with nobody at the Mac.
- Recording export.
- [Credentials](credentials.md) that stay out of your machines.
- [Agent sandboxes](agent-sandbox.md).
- [Making templates](templates.md). Making machines from a template is in Free.
- [Pushing templates](registries.md) to a registry. Pulling one is in Free.
- A [test matrix](matrix.md), [CI runners](ci-runners.md), and [agent trajectories](trajectories.md).

## What Team adds

- Everything in Pro, for each named seat.
- [Audit export](audit-export.md) to your log collector.
- [Your team's images](registries.md#make-a-machine-from-your-teams-image) in New Machine.
- [Organization policy](organization-policy.md). Its keys apply in every edition, so a Free Mac follows them too.

## See your edition

Choose **OSMates > Settings**, then click **Account**. The pane shows your edition, why this Mac runs it, and what Pro and Team add.

To see the same in Terminal:

```sh
osmates account
```

To use your plan on this Mac, [sign in to your account](account.md).

## If a setting needs Pro

A setting that needs Pro is dimmed while it's off, with "Requires OSMates Pro." under it. Click **See Plans** to compare editions.

A setting you turned on earlier stays on, and you can still turn it off. Running machines never stop because of your edition.

## After Pro's year of updates

Pro comes with a year of updates. A release runs as Pro or Free by the date it came out:

| Release dated | Runs as |
|---|---|
| Up to the end of your first year, older releases included | Pro, for good |
| Within a later year you paid for | Pro, for good |
| After your last year ends | Free |
| Between a year's end and a renewal paid after it | Free, and renewing again doesn't change that |

OSMates doesn't install a release that would run as Free. To install it anyway, choose **OSMates > Settings**, click **Updates**, then click **Install Anyway**.

To renew, choose **OSMates > Settings**, click **Account**, then click **Manage Account**. Renew before your year ends, and the next year starts where it ends. Renew later, and it starts on the day you pay.

Team has no year of updates. A seat covers every release while you hold it.
