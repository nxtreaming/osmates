# License

Who pays for OSMates, how a company buys it, and how the license file gets onto each Mac. The file only shows that you paid: OSMates works the same with or without it.

## Who pays

OSMates is free for personal, non-commercial use, non-profits and public or non-profit schools. Companies, government and self-employed people who use it for paid work pay per user, per year, for the official builds from osmates.com: signed and notarized builds and their updates, an invoice and a license file.

Each Mac that runs OSMates on its own for a company, such as a build server, counts as one user. A company can use OSMates for 30 days before it buys.

The source code and the builds are MIT-licensed either way. The price is on the [pricing page](https://osmates.com/pricing).

## Buy it

Buy on the pricing page with the number of people and the name to put on the license. Paddle, the reseller, runs the checkout and emails your receipt and invoice.

The license file comes by email from beta@osmates.com, as `OSMates-License.osmateslicense`. You get a new file when you buy, when the subscription renews and when the number of people changes. Nothing else is mailed.

## Install the license file

Open the file on each Mac that uses OSMates, in any of these ways:

- Double-click it in Finder or in Mail. OSMates opens Settings > License, which shows who it's for.
- Choose Add License File… in Settings > License, or drop the file on that pane.
- Run `osmates license install <file>`.

A newer file of the same license replaces the old one; an older one is refused, so a stale email can't undo a renewal. A file for another license replaces the one on the Mac.

`osmates license` shows the file: who it's for, the number of people, the end of the paid period and the date the file is valid until. `osmates license remove` takes it off the Mac.

## Macs under device management

A configuration profile can set the license on every Mac. It forces the key `License` in the preference domain `com.osmates.OSMates`, with the license file's text as its value. While the profile sets it, Settings > License and `osmates license` say "Set by your organization." and don't change it.

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>PayloadType</key>
    <string>Configuration</string>
    <key>PayloadVersion</key>
    <integer>1</integer>
    <key>PayloadIdentifier</key>
    <string>com.example.osmates-license</string>
    <key>PayloadUUID</key>
    <string>9F3C2A61-0D4B-4E8A-B5C7-2E1F6A3D8B90</string>
    <key>PayloadDisplayName</key>
    <string>OSMates License</string>
    <key>PayloadContent</key>
    <array>
        <dict>
            <key>PayloadType</key>
            <string>com.apple.ManagedClient.preferences</string>
            <key>PayloadVersion</key>
            <integer>1</integer>
            <key>PayloadIdentifier</key>
            <string>com.example.osmates-license.preferences</string>
            <key>PayloadUUID</key>
            <string>4B7E1D92-6A3F-4C05-8E2B-D9F0A1C6E347</string>
            <key>PayloadContent</key>
            <dict>
                <key>com.osmates.OSMates</key>
                <dict>
                    <key>Forced</key>
                    <array>
                        <dict>
                            <key>mcx_preference_settings</key>
                            <dict>
                                <key>License</key>
                                <string>paste the text of OSMates-License.osmateslicense here</string>
                            </dict>
                        </dict>
                    </array>
                </dict>
            </dict>
        </dict>
    </array>
</dict>
</plist>
```

Each renewal brings a new file, so update the profile with it. To check a fleet, run this on each Mac:

```sh
osmates license --json
```

It prints the license's ID, licensee, number of people, `paidThrough`, `validUntil` and `standing` (`paid`, `grace` or `ended`), whether a profile set it and any problem with the file.

## What the app never does

- It never locks anything, with or without a license file, and an ended file stops nothing.
- It never reminds you, shows a badge or counts down days.
- It never sends anything about your license. The file stays on your Mac, and `osmatesd`, the machines and the MCP server never read it.

## Renewal

A subscription renews each year. The file is valid 30 days after the paid period ends, so a renewed file has time to reach a Mac that's offline or under device management. Once that date passes, Settings > License says the license ended, and nothing else changes.

To stop renewing, use the link in your latest license email: one button turns renewal off, and the same page turns it back on. Paddle's customer portal at paddle.net works too. Refunds are in full for 30 days: see [refunds](https://osmates.com/refund).
