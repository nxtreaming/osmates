---
status: proposed
date: 2026-11-12
---

# ADR-0189: The engine's EDID offers the display's size at 120 Hz in a CTA-861 extension, and its window draws at the Mac screen's rate

## Context

The engine's virtio GPU serves an E-EDID 1.4 base block whose preferred timing is the display's size at CVT reduced
blanking, 60 Hz or else 30 Hz ([ADR-0030](0030-virtio-gpu.md) point 3, [ADR-0044](0044-display-follows-the-window.md)
point 4). `FramebufferView` draws from its `NSView.displayLink`, unpaused with the default frame rate range while a
frame waits and paused at the first step without one ([ADR-0048](0048-the-machine-window.md) point 17). Mac screens
with ProMotion refresh at up to 120 Hz.

What the standards and the platform give:

- E-EDID 1.4: a detailed timing holds the pixel clock in two bytes of 10 kHz, at most 655.35 MHz, and 12 bits a side.
  Byte 126 counts extension blocks; every block has its own checksum.
- CVT 1.2: reduced blanking (160 pixels, 460 µs of vertical blanking at least) is defined for multiples of 60 Hz.
  `VBI_LINES` is the whole lines in 460 µs plus one, and the sync lines follow the exact aspect ratio (4:3, 16:9,
  16:10, 5:4, 15:9, else 10). At 120 Hz the clock fits a detailed timing up to 2560 x 1897, 1920 x 2481 or
  2880 x 1696: 1920 x 1200 needs 317 MHz, 2560 x 1600 552.75 MHz, 2880 x 1800 695.25 MHz and 3024 x 1964 794.25 MHz.
- CTA-861-G 7.5: an extension of tag `02h`, version 3, gives in byte 2 the offset `d` of its detailed timings, 4
  when it has no data blocks, and in byte 3 the count of native timings and its colour and audio flags. Its detailed
  timings run from `d` to the checksum.
- `NSScreen.maximumFramesPerSecond` is a screen's highest refresh rate: 120 on ProMotion. A display link's
  `preferredFrameRateRange` asks for a minimum, maximum and preferred rate, and `NSView.displayLink(target:selector:)`
  follows the screen the view is on.

What the source of virtio-win's `viogpudo` says (0.1.302, which OSMates ships, and master on 2026-11-12):

- It reads the device's EDID with `GET_EDID` and hands Windows all 256 bytes through
  `DxgkDdiQueryChildDescriptor`.
- Its own mode list takes established, standard and established III timings, the size from `GET_DISPLAY_INFO`, and
  VICs of a CTA-861 extension, but no detailed timing.
- `GetCTA861Data` takes any extension whose tag is 2 or more. `AddEdidModes` reads every byte from 4 to `d - 2` as a
  VIC, block headers and other blocks included, and `GetVICResolution` indexes its table with the byte less one, so
  a 0 reads before the table. The table gives VIC 69 as 1650 x 750 and interlaced formats at their field height.
- `BuildVideoSignalInfo` gives every VidPN source, target and monitor mode a vertical frequency of
  `D3DKMDT_FREQUENCY_NOTSPECIFIED`, so Windows takes no refresh rate from the driver's modes.

Linux's virtio-gpu reads as many blocks as the reply's size holds, and its EDID parser adds a CTA-861 extension's
detailed timings to the connector's modes.

## Decision

1. **EDID.** `EDID` takes `offersHighRefresh`, which the engine's virtio GPU sets for every scanout. Where CVT reduced
   blanking at 120 Hz fits a detailed timing, the EDID is 256 bytes: the base block as before, with one extension
   counted, and a CTA-861 extension of version 3 with `d` at 4, no data blocks, byte 3 `02h` (two native timings,
   no underscan, audio or YCbCr), the display's size at 120 Hz, zeros and its checksum. Elsewhere the base block alone
   goes, as before. The preferred timing stays 60 Hz. Virtualization.framework's accelerated GPU offers no 120 Hz.
2. **CVT.** `VBI_LINES` is whole lines plus one, and the sync lines come from the exact aspect ratio, as CVT 1.2 has
   them; the encoder had one line less where 460 µs is a whole number of lines (2431 lines at 60 Hz, 1181 at 120 Hz)
   and approximated the aspect ratio.
3. **No video data block.** With `d` at 4, `viogpudo` 0.1.302 reads no byte as a VIC, so it lists no wrong mode.
4. **Drawing.** `FramePacing` sets the display link's range while the GPU's frames come: the window's screen's
   `maximumFramesPerSecond` as the maximum, the lower of that and 120, the fastest the EDID offers, as the preferred
   rate, and the lower of 60 and the preferred rate as the minimum. A screen that gives no rate counts as 60 Hz.
   The window follows a change of screen or of the screen's mode. The link runs on for 250 ms after the guest's last
   new frame, then pauses. The ramfb's 30 frames a second and the hidden window's nothing stay.
5. **Driver.** `viogpudo`'s parsing of the extension is fixed upstream, as a change OSMates proposes to virtio-win:
   only a CTA-861 extension of version 3 with a valid checksum and `d`, its data blocks walked one by one, VICs only
   from video data blocks with the native flag and VICs 193 to 219, a corrected VIC table, and every detailed timing
   of the base block and the extension in the mode list. OSMates keeps shipping virtio-win's signed driver and takes
   the change with a release that has it.

## Consequences

- A Windows or Linux guest on the engine can choose 120 Hz at its display's size up to about 2560 x 1600, and starts
  at 60 Hz. A Retina display that fills a MacBook Pro's screen, 3024 x 1964 at scale 2, stays at 60 Hz.
- The window draws up to 120 times a second on a ProMotion screen while the guest draws, and 60 on other screens;
  250 ms after the last frame it stops, so an idle machine costs what it did.
- With `viogpudo` 0.1.302, Windows gets the extension, but no refresh rate from the driver's modes and no 120 Hz mode
  of the driver's own. The patch above gives the driver the 120 Hz timing's size, not its rate: Windows' 120 Hz needs
  `viogpudo` to carry each timing's rate into its VidPN modes, a second change after this one.
- Sizes whose 120 Hz clock passes 655.35 MHz need a timing a detailed timing cannot hold: CTA-861's Type VII timing
  data block or a DisplayID 2.0 extension.
- Not yet seen in a guest: the EDID Windows and Linux read, the modes they list, the rate Windows shows, and the
  window's rate on a ProMotion and a 60 Hz screen.

## Alternatives

- 120 Hz as the preferred timing: every guest would draw twice the frames on a 60 Hz screen, and the EDID cannot
  follow the window to another screen, since `viogpudo` reads it only when it starts.
- A second detailed timing in the base block: valid E-EDID, and the patched driver reads it too. The extension keeps
  the base block the same on both engines and has room for CTA-861's timing data blocks past 655.35 MHz.
- A video data block with VICs 47, 63 and 118: `viogpudo` 0.1.302 would read its header byte as VIC 65 to 71, which
  adds 1280 x 720 to every display, or 1650 x 750 for VIC 69, and skip its last VIC; and the VICs are fixed sizes the
  window never asks for.
- A DisplayID 2.0 extension with Type VII timings for larger sizes: `viogpudo` 0.1.302 takes a block of tag `70h`
  for CTA-861 and reads its bytes as VICs.
- Pacing the link at the guest's own rate, rounded to one the screen has: a frame that just misses a step waits a
  whole period longer, and a rate measured at the link's steps cannot rise above them.
- Holding `RESOURCE_FLUSH` replies until the Mac's next refresh, to pace the guest: the device's queue serves every
  command in order, and `viogpudo`'s presents would stall behind it.
- `CVDisplayLink`: deprecated for the view's, window's and screen's display links.

## Amendments

- Point 4 is amended by [ADR-0157](0157-accelerated-linux-graphics.md) (2026-11-12): the link also ticks the presenter
  of an accelerated GPU's scanout, and runs on while a present waits or is on its way.
- Point 1 is amended by [ADR-0206](0206-retina-and-hdr-displays-for-windows.md) (2026-11-13): a machine with HDR has
  the extension too, with CTA-861.3's HDR static metadata and the colorimetry data blocks before the 120 Hz timing,
  the colorimetry block last so that the byte `viogpudo` 0.1.302 skips is its 0; without HDR the bytes stay.

Tests: `EDIDRefreshTests`, `EDIDTests`, `VirtioGPUTests.tellsItsDisplayAndEDID`, `FramePacingTests`, `RedrawScheduleTests`, `IntegrationTests.HypervisorEngine.ubuntuListsTheSizeAt120Hz`.
