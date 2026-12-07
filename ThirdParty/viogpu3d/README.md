# viogpu3d

The Microsoft-signed Windows 3D driver package for virtio GPUs on Arm64: a WDDM kernel driver of Red Hat's viogpu
lineage, a Direct3D 11 user-mode driver, Mesa's Venus Vulkan driver and a display resolution service. OSMates carries
the release's zip unchanged and installs it on a Windows machine's accelerated GPU
([ADR-0193](../../docs/adr/0193-accelerated-gpu-on-the-engine.md)).

- Taken from: release `v0.6` of the repository `component.json` names as `homepage`, the asset at `source.url`, with
  the SHA-256 GitHub lists for it. The repository keeps only the notices: `scripts/build/build-guest-agent.sh`
  downloads the zip into `.build/viogpu3d`, stops when its SHA-256 differs, and puts it in the app's
  `WindowsDrivers/viogpu3d`.
- Unchanged: `viogpu3d.cat` covers every file in the zip and is signed by Microsoft Windows Hardware Compatibility
  Publisher for an attested submission, so Windows loads the driver with Secure Boot on and test signing off. Any
  change to a file breaks that signature, so OSMates changes none, and Device Manager names the device and the
  provider as the INF does.
- What OSMates pins in `WindowsGraphicsDriver.current`: the zip's SHA-256, where it keeps the INF, and DriverVer's
  version, 100.6.101.58000, by which a guest's devices show the package.
- What the driver needs of the host: the device features VIRGL, RESOURCE_BLOB and CONTEXT_INIT, the host-visible
  region, the capability sets VIRGL, VENUS and Direct3D's 7, whose wire format 2 its user-mode driver checks exactly,
  and a VM of 4 KiB pages, as it takes no `BLOB_ALIGNMENT`.
- Notices: `LICENSE` (BSD-2-Clause, the kernel driver), `LICENSE-virtio` (BSD-3-Clause, the virtio library the
  kernel driver links), `LICENSE-viogpusc` (BSD-3-Clause, the service and its session agent), `LICENSE-venus-hw`
  (MIT, a header the kernel driver compiles), `LICENSE-umd` (MIT, the Direct3D user-mode driver), Mesa's
  `licenses/MIT`, `LICENSE-softfloat` and `LICENSE-xxhash`, and `licenses/Apache-2.0`, for the user-mode driver's
  generated protocol header and Mesa's BLAKE3. Help > Acknowledgments shows them.

To take a newer release, update `version` and `source` in `component.json` and the notices that changed; in
`WindowsGraphicsDriver.current`, the zip's SHA-256 and its new version first in `versions`, keeping the older ones,
which a start on the 2D GPU still removes; check the user-mode driver's wire format against the renderer's; and run
the Windows 3D round of `docs/development/guest-tests.md`.
