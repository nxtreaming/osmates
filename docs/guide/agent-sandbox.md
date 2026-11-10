# Give an agent a sandbox

Run work you don't trust, such as code an agent downloaded, in a temporary clone that is deleted when it stops.

Clone a machine with the `agent-sandbox` preset:

```sh
osmates vm clone dev scratch --preset agent-sandbox
osmates vm start scratch
```

An agent does the same with `vm_clone` and `preset` set to `agent-sandbox`. Sandboxes need [OSMates Pro](editions.md#what-pro-adds).

To start from the [template for agents](templates.md#the-template-for-agents), a small Debian machine without a desktop, leave out the source:

```sh
osmates vm clone scratch --preset agent-sandbox
```

To run a coding agent inside a machine, use [`osmates code`](code.md).

## What the sandbox does

- It's deleted when it stops.
- It has no shared folders and no shared clipboard.
- It records agent sessions.
- Windows and macOS sandboxes are muted.
- Its network access is never Open.
- A Windows or macOS guest keeps its screen on and unlocked while idle.

Nobody can share a folder or the clipboard with a sandbox or set its network access to Open, including you. An agent can only narrow its access.

## Network access

Access depends on the source machine:

- A source with Open access gives **Allowed Destinations Only**, with the package registry, GitHub and model API presets.
- A source with **Allowed Destinations Only** or **Blocked** keeps that mode and its rules. `host` rules and ranges that reach a private or local address are dropped, and `vm clone` lists them.

The filter is on from the first packet. On a shared network, the sandbox reaches no other machine unless a rule allows it.

To add a rule back:

```sh
osmates vm egress scratch --allow <rule>
```

For modes and rules, see [Limit what a machine reaches](egress.md#limit-what-a-machine-reaches).

## Keep the screen on

When the guest agent connects, the guest's sleep, screen saver and screen lock are turned off. Linux desktops in the library never lock or blank, so nothing changes there.

Run `osmates vm events scratch` to see whether the guest took the settings. If a setting didn't take, it's tried again at the next connection.

Windows may report no internet connection. Allowed destinations still work.

Two Windows cases need action:

- **The source had a machine inactivity limit.** Windows applies the change after a restart. Restart it from inside the guest. The sandbox keeps running.

  ```sh
  osmates vm exec scratch -- shutdown.exe /r /t 0
  ```

- **A Group Policy sets the screen saver or a display or sleep timeout.** OSMates doesn't override it. The event names the policy. Change it in the source machine.
