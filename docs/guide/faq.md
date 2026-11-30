# Questions

Short answers about what OSMates runs, Windows graphics, licenses, plans, remote access and data collection.

## Does it run on Linux or on an Intel Mac?

No. OSMates needs macOS 27 or later on a Mac with Apple silicon. See [Requirements](requirements.md).

## Does Windows get 3D?

Yes, in software. Windows doesn't use your Mac's GPU. macOS machines get Metal. Linux machines get OpenGL ES 3.0 with 3D acceleration, and Vulkan 1.4 on Linux 7.2 or later. See [Use 3D graphics](windows-use.md#use-3d-graphics).

## How does Windows run?

OSMates' own engine runs Windows. Apple's Virtualization framework runs macOS and, by default, Linux. A Linux server can [run on OSMates' own engine](linux.md#run-a-server-on-osmates-own-engine) instead.

## Do I need a Windows license?

Yes. Bring a license for each machine, clones included. See [Activate Windows](windows.md#activate-windows).

## Can I run x64 systems?

No. Every machine runs an Arm64 system. Windows 11 for Arm runs x64 programs itself. Linux runs x86_64 programs through Rosetta. See [Run x86_64 programs with Rosetta](linux-use.md#run-x86_64-programs-with-rosetta).

## How many macOS machines can I run?

Two at a time. That's Apple's limit. OSMates Free also stops at two machines of any system. A third can wait for one to stop. See [Run two macOS machines at once](macos.md#run-two-macos-machines-at-once).

## Does Free need an account?

No. Free runs without signing in, and a Mac that isn't signed in sends nothing to an account. You sign in only to use a Pro or Team plan. See [Sign in to your account](account.md).

## Which plan do I need for work?

Work use needs Pro or Team. Pro is for one person on up to 3 Macs. Team gives Pro to each named seat of an organization, with features for organizations. Free covers personal use, learning and teaching, unpaid open-source work, non-profits and public or non-profit schools. See [Choose an edition](editions.md).

## How many Macs can use my plan?

Up to 3 for each person with Pro, and up to 3 for each Team seat. To use another Mac, remove one you no longer use in **Settings > Account > Macs…**. The removed Mac runs Free. See [Free a place for another Mac](account.md#free-a-place-for-another-mac).

## Can I use Pro on a Mac without internet?

Yes. Make an activation file for the Mac's machine ID on your TablePro Account at account.tablepro.app, then import it on the Mac. A Pro file lasts up to a year, and a Team file up to 30 days. See [Activate a Mac without internet](account.md#activate-a-mac-without-internet).

## What happens after Pro's year of updates?

Every release dated up to the end of your year keeps Pro, for good. A later release runs as Free. You can renew at any time. A renewal covers releases dated from the day you pay. A release dated between the end of your year and a renewal paid after it runs as Free. See [After Pro's year of updates](editions.md#after-pros-year-of-updates).

## Can I use my machines from another device?

Yes. A paired Mac opens your machines in its own windows. See [Open a host's machine](remote.md#open-a-hosts-machine). A browser in your tailnet views and drives them too. See [View and drive a machine](remote.md#view-and-drive-a-machine). From other devices, use Screen Sharing or Remote Login. See [Use your machines from another device](remote.md#use-your-machines-from-another-device).

## What does OSMates collect?

Crash reports and usage statistics are off until you turn them on. Update checks send your IP address and app version to osmates.com. A signed-in Mac also checks its account once a day. See [Send crash reports and usage statistics](diagnostics.md#send-crash-reports-and-usage-statistics) and [What a signed-in Mac sends](account.md#what-a-signed-in-mac-sends).
