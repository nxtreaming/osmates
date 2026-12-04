---
status: accepted
date: 2026-11-11
---

# ADR-0175: A Linux machine with 3D acceleration takes its keyboard and pointer from the guest agent's uinput devices

## Context

- A run with the accelerated GPU has no framework graphics device, so the guest's compositor has one GPU to choose
  ([ADR-0157](0157-accelerated-linux-graphics.md) point 2). ADR-0157 kept the framework's USB keyboard and pointing
  device and its `VZVirtualMachineView` for input (points 2 and 5).
- A guest check on 2026-11-11 found that the view hands nothing to those devices without a framework display. On
  Debian 13 Desktop and Omarchy with 3D on, the guest listed "Apple Inc. Virtual USB Keyboard" and "Virtual USB
  Digitizer", and no key, button, wheel or motion event reached either. The pointer stayed at the screen's centre, and
  agents' typing and clicks came back unverified. No public API gives input to those devices but the view.
- virtio-input (VIRTIO 1.3, 5.8) is the standard device, and Linux's `virtio_input` driver serves it. The driver reads
  the configuration as queries: it writes `select` and `subsel`, then reads `size` and `u`, so the device answers each
  query. `VZCustomVirtioDevice` tells its delegate of queue notifications, `DRIVER_OK`, pauses, resets and stops, but
  not of the driver's writes to the device-specific configuration. The device can only replace that configuration
  whole, later, with `update(_:completionHandler:)`. The driver makes every query before `DRIVER_OK`, with no queue
  notification between them. A virtio-input device on this API cannot answer one.
- A framework graphics device beside the custom GPU would let the view give input. The guest would then have two GPUs
  for its compositor to choose between, the reason for point 2. Hiding one needs rules in each guest, and the second
  display needs every resize too, or the view maps the pointer onto another aspect.
- Linux's uinput (Documentation/input/uinput.rst) makes input devices from a program, which evdev, libinput, X and
  Wayland compositors take as any other. The guest agent runs as root in every Linux machine OSMates makes, on vsock,
  and a second connection to its port already carries a view's capture
  ([ADR-0174](0174-remote-view-and-control.md) point 4).

## Decision

1. **The devices.** The agent makes "OSMates Keyboard" and "OSMates Tablet" with uinput, on the virtual bus, at the
   first `input/open`, and keeps them while it runs. A new connection is then no new device to the compositor.
   - The keyboard has every key code from 1 to 248, the kernel's key repeat, and the Num Lock, Caps Lock, Scroll
     Lock, Compose and Kana lights.
   - The tablet has `BTN_LEFT`, `BTN_RIGHT`, `BTN_MIDDLE`, `BTN_SIDE` and `BTN_EXTRA`, `REL_WHEEL` and `REL_HWHEEL`
     with their high-resolution pairs, and `ABS_X` and `ABS_Y` from 0 to 32767. It has no `INPUT_PROP_DIRECT`, so
     udev and libinput take it as an absolute mouse, as they take QEMU's virtio tablet.
   - The guest scales the axes to its display's size, so the pointer stays right after a resize through the EDID.
2. **The connection.** While an accelerated run is on, the worker opens a second connection to the agent's port,
   says `hello` on protocol 2 and sends `input/open`, which takes no parameters.
   - The Linux agent answers it inline on a vsock connection with nothing else in flight, one connection at a time;
     a second gets -32003. A guest without uinput gets -32000 with the reason.
   - From the answer the connection carries virtio-input's `virtio_input_event` (VIRTIO 1.3, 5.8.6.1) both ways:
     type, code and value, 8 bytes, little endian.
   - The worker's events name only what the devices have. Each change ends with `SYN_REPORT`, which the agent writes
     to each device it wrote since the last one. An event the devices don't have closes the connection.
   - At the open and after each change of the keyboard's lights, the agent sends the five lights, then
     `SYN_REPORT`. The worker reads nothing else and closes the connection on anything else.
   - The agent lets go of what a connection pressed when it ends.
   - The worker opens a new connection 1 second after one ends or no agent listens, and 10 seconds after the agent
     refused or lacked the method, which it logs once. It stops when the run ends.
3. **Keys.** A key's code is the one Linux's HID input gives the usage the engine's USB keyboard reports for it
   (`KeyboardUsage`, by `hid_keyboard` in `drivers/hid/hid-input.c`). The guest gets each key as from a USB keyboard,
   and every key has one, Print Screen, Pause and F13 to F24 among them.
   - Send Keys offers the machine the engine's entries, the Keys a Mac Keyboard Lacks submenu included
     ([ADR-0054](0054-keyboard-shortcuts-and-layouts.md) point 12). A paired Mac's listing says whether a machine
     has 3D acceleration, so the remote window offers the same.
4. **The window.** An accelerated run's window has no framework view.
   - The view under the scanout takes the focus and the person's pointer: a move, a press, a release and the wheel
     at the guest pixel under it. A trackpad's points become notches as on the engine
     ([ADR-0113](0113-precise-scrolling-and-relative-pointer-capture.md)).
   - The window's capture sends the person's keys from its router ([ADR-0048](0048-the-machine-window.md),
     [ADR-0054](0054-keyboard-shortcuts-and-layouts.md)), with its release chord and its release of what
     the guest holds of the person's.
   - Both go to the machine as the window's input, which the runner hands it in its input turns, as on the engine.
   - The Mac's pointer hides over the display, where the guest draws its own, and shows while an agent drives
     ([ADR-0085](0085-the-agents-pointer-and-taking-control.md)). Capture Pointer stays unavailable, as on the framework's
     view.
5. **Actions as events.** Agents', views' and the person's actions become events by the framework view's rules:
   - a key change at the keyboard's pace ([ADR-0066](0066-keys-at-a-measured-pace.md));
   - 50 ms when input moves between the keyboard and the tablet, since a compositor may read two devices' events in
     either order;
   - a press with the position it is at, and a button's changes at least 30 ms apart, since libinput takes a press
     within 25 ms of a release for the button's bounce;
   - the wheel as `REL_WHEEL_HI_RES` at 120 a notch, and `REL_WHEEL` each time those make a whole notch, as Linux's
     HID input sends them, in events of at most 10 notches 10 ms apart;
   - a view's hand-off inside its gate ([ADR-0174](0174-remote-view-and-control.md) point 12);
   - keys and buttons held until they come up, let go at a takeover.
   Without the connection, input fails with "the guest agent has not opened the machine's keyboard and tablet yet".
6. **Devices.** An accelerated run has no framework keyboard or pointing device.

## Consequences

- Debian 13 Desktop and Omarchy keep 3D acceleration on: their agent installs while the machine is made.
- Input reaches the guest once its agent runs. The firmware, the boot menu, an initramfs prompt and an emergency shell
  get no keys; the person turns 3D acceleration off for them. A machine without the agent has no input with 3D on.
- The guest lists one keyboard and one pointer, the agent's.
- An update of the agent ends its devices with it; the next agent makes them again within about a second.
- The agent reads the worker's events, and the worker the agent's lights, each bounded and fuzzed: `agent_input` and
  `input-lights`.

## Alternatives

- **virtio-input on `VZCustomVirtioDevice`.** The device never learns which query the driver asks, as above. A macOS
  that tells a custom device of configuration writes would let virtio-input replace the agent's devices.
- **The framework's graphics device beside the custom GPU.** Two GPUs for the compositor to choose between, rules in
  each guest to hide one, and a second display to keep the same size.
- **Events into a hidden framework view, or private SPI.** The view gives nothing without its display, and private
  interfaces are refused ([ADR-0002](0002-public-apis-only.md)).
- **3D acceleration off by default until the API allows virtio-input.** The desktops would lose the GPU to keep the
  boot menu's keys.

## Amendments

- Points 1 and 4 are amended by [ADR-0226](0226-displays-extend-one-desktop.md) (proposed, 2026-12-04): the tablet
  takes each display's points through the desktop's layout, which every desktop spreads it over, display 0's alone
  until the agent reports it. Each display of the accelerated GPU's 4 ports has a view of its own under its scanout.
  The Mac pointer wears the guest's cursor once the agent opened the tablet, and shows the arrow before, while the
  frames draw the guest's cursor in.
