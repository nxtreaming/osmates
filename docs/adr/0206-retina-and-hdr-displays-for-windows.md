---
status: proposed
date: 2026-11-13
---

# ADR-0206: A Windows display on the engine reaches a 5K screen's size at Windows' own 200%, and HDR shows a guest's 16-bit floating-point scanout in EDR

## Context

A Windows display on the engine is at most 4088 x 4095 ([ADR-0044](0044-display-follows-the-window.md)), so a window
on a 5K or 6K screen scales the display up. Its EDID gives no physical size, and the agent's `display/set` writes the
scale. The guest has no HDR.

What the standards and Windows give a large display:

- E-EDID 1.4: a detailed timing holds 12 bits a side and a 655.35 MHz clock. 5120 x 2880 at 60 Hz needs 938 MHz.
- Microsoft's "Display" page of the Windows hardware component guidelines, sections "Display descriptors" and
  "DisplayID 2.0 requirements": Windows needs the physical size for DPI scaling. A DisplayID 2.0 extension counts on
  Windows 11 only, and only when it qualifies: a product identification block first, a Type VII timing first among
  the mode blocks, and a display parameters block. Windows ignores DisplayID 1.x.
- Microsoft's default scale (Guidance for Rounded Display Bezels): density from the diagonal, optimal zoom = density x
  viewing distance / (96 x 28), with 28 inches for a monitor and 24.5 for a laptop, rounded to 100% below 1.2, 125%
  below 1.43, 150% below 1.78, 200% below 2.32, and capped by the vertical resolution: 200% from 1440 lines, 250% from
  1800. viogpudo reports its target as `D3DKMDT_VOT_HD15`, a monitor.

What `viogpudo` (0.1.302 and master `2775c3d`) allows:

- At each start it backs its framebuffers with the larger of BAR 0 and its largest mode at 4 bytes a pixel, and
  `IsSupportedVidPn` refuses a later mode past that memory. BAR 0 is 64 MiB: 16,777,216 pixels. 5120 x 2880 is
  14,745,600; Apple's 6K display, 6016 x 3384, is 20,357,184.
- Its mode list holds the size `GET_DISPLAY_INFO` gives, whatever the EDID says.
- `DxgkDdiQueryDeviceDescriptor` hands Windows 256 bytes of EDID. `GetCTA861Data` takes block 1 when its tag is 2 or
  more and its byte 1 is 3 or more, and reads every byte from 4 to d - 2 as a VIC, the table entry before the first for
  0 ([ADR-0189](0189-120-hz-on-the-engine.md)). A DisplayID block in block 1 passes both checks, and its extension
  count, always 0, is one of the bytes it reads.
- Its source modes are `D3DDDIFMT_A8R8G8B8` only, and its present takes 4 bytes a pixel.

What HDR needs in Windows:

- Microsoft's "Use DirectX with Advanced Color on high/standard dynamic range displays": in HDR, DWM composes in
  scRGB, BT.709's primaries with linear FP16 values where 1.0 is 80 cd/m², and the display kernel converts to BT.2100
  PQ for the wire ("System composition using a high bit-depth, canonical color space", "Match your app's reference
  white to the OS SDR reference white level"). HDR needs a WDDM 2.7 driver ("Graphics driver (WDDM)"). The default
  SDR white is 80 cd/m² ("Updates for IddCx versions 1.10 and later", "SDR white level").
- A WDDM driver says it can with `DXGK_DISPLAY_DRIVERCAPS_EXTENSION` (`HdrFP16ScanoutSupport`,
  `HdrARGB10ScanoutSupport`, `Hdr10MetadataSupport`) and with `HighColorSpace` in `DXGK_MONITORLINKINFO_CAPABILITIES`
  through `DxgkDdiUpdateMonitorLinkInfo`, takes the 3x4 matrix through `DxgkDdiSetTargetGamma`, and gets each plane's
  colour space and HDR metadata with its presents.
- A display-only driver has none of these: `KMDDOD_INITIALIZATION_DATA` lists no `DxgkDdiUpdateMonitorLinkInfo`,
  `DxgkDdiSetTargetGamma`, `DxgkDdiSetTimingsFromVidPn` or multiplane present, and `DXGKARG_PRESENT_DISPLAYONLY` has
  bytes per pixel and a pitch, no colour space. So Windows offers no HDR on `viogpudo`.
- An indirect display driver of IddCx 1.10 (Windows 11 22H2 September update, 24H2) can ("Updates for IddCx versions
  1.10 and later", "Reporting adapter HDR support"): it sets
  `IDDCX_ADAPTER_FLAGS_CAN_PROCESS_FP16`, reports its targets' HDR in `EVT_IDD_CX_ADAPTER_QUERY_TARGET_INFO` and gets
  FP16 frames with their metadata from `IddCxSwapChainReleaseAndAcquireBuffer2`. It is a UMDF driver, which has no
  DMA to drive a virtio device.
- The monitor's side: CTA-861.3's HDR static metadata data block (EOTFs, static metadata type 1, the luminance a
  sink wants) and the colorimetry data block (BT.2020 RGB), CTA-861-G 7.5.13 and 7.5.5. Windows takes HDR from a
  CTA-861.3 block in an EDID (the "Display" page, "HDR display descriptor requirements").

What virtio carries: VIRTIO 1.3's 2D formats (5.7.6.8) are 8-bit only, and no command carries a colour space or HDR
metadata. A 3D resource (`VIRTIO_GPU_F_VIRGL`) has any virgl format, `R16G16B16A16_FLOAT` among them, and
`SET_SCANOUT` takes it.

What the Mac gives (Apple's "Displaying HDR content in a Metal layer" with its "Using color spaces to display HDR
content" and "Using system tone mapping on video content", and the reference pages of
`CAMetalLayer.wantsExtendedDynamicRangeContent`, `CAEDRMetadata.hdr10(minLuminance:maxLuminance:opticalOutputScale:)`
and `NSScreen.maximumPotentialExtendedDynamicRangeColorComponentValue`): a `CAMetalLayer` of `rgba16Float` in extended
linear sRGB with `wantsExtendedDynamicRangeContent` shows values above 1.0 in EDR, and `edrMetadata` from
`CAEDRMetadata.hdr10(minLuminance:maxLuminance:opticalOutputScale:)` tone maps them into the screen's headroom, where
`opticalOutputScale` is the cd/m² of 1.0. A layer of `bgr10a2Unorm` or `rgb10a2Unorm` in ITU-R 2100 PQ shows HDR10 as
it is. `NSScreen.maximumPotentialExtendedDynamicRangeColorComponentValue` above 1.0 says a screen shows EDR.

## Decision

1. **Size.** A Windows display on the engine is a multiple of 8 wide up to 8184 pixels a side, and at most 16,777,216
   pixels, 64 MiB at 4 bytes: a 5K screen's 5120 x 2880 and 5120 x 3200 fit, a 6K screen gets the largest size of its
   shape, 5456 x 3072. `DisplaySpec.Limits` gains `pixels`, which `fitted` keeps. Linux, macOS and Virtualization.
   framework keep their rules. BAR 0 stays 64 MiB, and so does the memory every Windows machine gives `viogpudo`. The
   accelerated GPU's copy of a blob scanout ([ADR-0193](0193-accelerated-gpu-on-the-engine.md) point 10) holds such a
   display too: up to 8192 pixels a side and 16,777,216 pixels, still 64 MiB at most, where it took 4096 a side; a
   rectangle past either gets `ERR_INVALID_PARAMETER`.
2. **Physical size.** A Windows display's EDID, on both of the engine's GPUs, gives its size at 109 points an inch, 218
   pixels an inch at scale 2 as Apple's 5K and 6K displays have: Microsoft's formula gives the machine's scale, 100% or
   200%, at a monitor's and a laptop's distance. The agent still writes the scale; the sign-in screen and Settings'
   recommendation now agree with it.
3. **EDID past a detailed timing.** Where neither 60 nor 30 Hz of the size fits a detailed timing, the base block
   prefers the half of it, the display in points at scale 2, at 60 Hz, with the whole display's physical size, and its
   feature support byte does not call that timing native (E-EDID 1.4 3.6.4), as the CTA-861 extension counts no native
   timing then; the driver lists the whole size from `GET_DISPLAY_INFO`. No DisplayID extension: `viogpudo` 0.1.302 would read its zero
   extension count as a VIC, and a third block would pass its 256 bytes.
4. **HDR setting.** `highDynamicRange`, absent for off, is a machine's setting where its GPU gives an EDID: on the engine
   with a display, and a Linux machine with 3D acceleration on Virtualization.framework. It changes while the machine
   is stopped: `osmates vm set --hdr` and `--no-hdr`, and Machine Settings > Display's High Dynamic Range where the
   guest's driver draws HDR and the window's screen shows EDR. `GuestOperatingSystem.displayDriverDrawsHighDynamicRange`
   is false for every system: `viogpudo` is display-only, and Linux's `virtio_gpu` offers 8-bit planes. So the switch
   shows for no machine, except to turn it off, and `vm set`, `vm info` and `vm_info` say the guest stays SDR. A spec
   leaves it out where the machine no longer takes it.
5. **HDR EDID.** With it, the EDID has a CTA-861 extension of version 3 whose data blocks are the HDR static metadata
   block (traditional SDR and SMPTE ST 2084, type 1, codes 138, 128 and 1: about 993, 800 and 0.00015 cd/m²) and the
   colorimetry block (BT.2020 RGB), last, so that the zero byte that ends it is the one `viogpudo` 0.1.302 skips; then
   the 120 Hz timing where it fits. A machine without HDR has the same bytes as before.
6. **HDR scanout.** A scanout carries its resource's virgl format. The window's layer follows it: 8-bit formats in
   sRGB as before; `R16G16B16A16_FLOAT` and `R16G16B16X16_FLOAT` as `rgba16Float` in extended linear sRGB, with HDR in
   EDR and `edrMetadata` of the EDID's range at an optical output scale of 80; 10-bit formats as `rgb10a2Unorm` or
   `bgr10a2Unorm`, in ITU-R 2100 PQ and EDR with HDR, in sRGB without. The presenter sets the layer before the drawable
   the frame goes to. A screenshot of a floating-point scanout reads it back sRGB-encoded, clipped at 1.0. Only the
   accelerated GPUs have 3D resources; the 2D GPU stays 8-bit.
7. **Driver.** The guest side is the WDDM 2.7 driver of the Windows 3D work, which has the DDIs above and scans out
   DWM's FP16 primary as a 3D resource of `R16G16B16A16_FLOAT`; `viogpudo` needs no change for 5K. What that driver
   must do is written down beside OSMates' fork work of [ADR-0183](0183-third-party-changes-in-forks.md), with
   `viogpudo`'s EDID reading for a DisplayID extension later; nothing is pushed.

## Consequences

- On a 5K screen a Windows machine draws 5120 x 2880 at 200%, one guest pixel per screen pixel, from the sign-in
  screen. Each frame the 2D GPU draws copies the frame, 56.25 MiB at 5K, 1.8 ms on an M4 Pro, and Core Animation
  uploads it, 2.25 times 2880 x 1800's cost.
- A 5K display has no 120 Hz: CVT at 120 Hz needs 1.9 GHz. Four 5K displays take 225 MiB of the 2D GPU's 256 MiB of
  resources, so a mode change there fails, as ADR-0188 says of 4088 x 4095.
- A 6K screen's window scales 5456 x 3072 up by 1.1. A 128 MiB BAR would hold 6016 x 3384, at 64 MiB more non-paged
  memory in every Windows machine.
- The HDR switch stays hidden until a guest driver draws HDR; until then HDR is an EDID and a layer path that unit tests
  check. With the signed `viogpudo` and HDR on, the driver lists a 1920 x 540 mode from the blocks.
- HDR content is tone mapped by macOS from the EDID's 993 cd/m² to the screen's headroom; on a screen without EDR it is
  clipped to SDR. Windows' SDR white at its default 80 cd/m² is the Mac's SDR white.
- The cursor of an FP16 scanout is blended as 8-bit sRGB values into linear ones, so its antialiased edges are a little
  darker. A screenshot of a 10-bit PQ scanout reads its PQ values as sRGB, washed out; converting PQ needs a shader
  the renderer's blit does not have.
- The renderer presents a floating-point scanout into the EDR layer's drawable with its values above 1.0, which a
  unit test checks on this Mac's GPU, and a person can look at a test pattern in EDR without a guest.
- Not yet seen in a guest: Windows at 5120 x 2880 with 200% recommended, and the HDR path with a driver.

## Alternatives

- A DisplayID 2.0 extension with a Type VII timing for the whole size: Windows 11's documented way, but `viogpudo`
  0.1.302 reads block 1 as CTA-861 and its zero extension count as a VIC, and a third block after the CTA-861 one would
  pass the 256 bytes it hands Windows. It waits for a signed driver with the fork's EDID patch.
- CTA-861's Type VII video timing data block: no Microsoft document says Windows reads it, and `viogpudo` 0.1.302
  reads its bytes as VICs.
- A 128 MiB BAR for 6K: every Windows machine would pay 64 MiB of non-paged memory for one display.
- The Mac screen's own physical size: a window is rarely the whole screen, and a density that follows the screen would
  change the EDID between runs.
- HDR in `viogpudo`: a display-only driver gets 32-bit presents and none of the HDR DDIs.
- An IddCx 1.10 driver beside `viogpudo`: it would pass each FP16 frame, 118 MiB at 5K, through escapes into the
  display-only driver, and Windows would have the display-only driver's monitor too.
- A 2D format of 16 or 10 bits: VIRTIO defines none, and a colour space would need a command of OSMates' own.
- 10-bit PQ as the host's only HDR format: Windows composes in FP16 scRGB, which the layer takes as it is.
- The screen's EDR headroom in the EDID's luminance: the EDID would change with the screen; macOS's tone mapping
  adapts the fixed range to any screen.

Tests: `EDIDRetinaTests`, `DisplayRetinaTests`, `HighDynamicRangeTests`, `ScanoutPresentationTests`,
`VirglDeviceScanoutFormatTests`, `VirglDeviceScanoutBlobTests.copiesA5KDisplayAndNoMore`,
`VirglRendererTests.presentsAHalfFloatScanoutWithItsExtendedRange`,
`VirtioGPURetinaTests`, `VirtualMachineToolboxHighDynamicRangeTests`, `MachineSettingsModelTests.offersHDROnlyWhereTheGuestDrawsIt`,
`setsHDROnWindowsWithTheDriversCost`, `refusesHDRWhereNoEDIDSaysIt`; `ScanoutHDRLookTests` for a person to look at.
