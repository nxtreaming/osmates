# ADR-0114: Windows drivers change after a snapshot, the firmware framebuffer is the display's way back, graphics run on WARP, and OSMates never activates Windows

- Status: proposed. Roadmap WG-09, WG-10 and WG-12. Accepted once `IntegrationTests.Windows`' steps
  `windows-drivers`, `graphics`, `display-fallback` and `basic-display`, and the license reads of `snapshot-revert`,
  `clone` and `moved-bundle`, pass twice in a group run on main on a clone of the Windows base, and
  `IntegrationTests.Update` (`suspendsAWindowsCloneAcrossABuild`) passes once with the update variant and the base.
  Amends:
  - points 4 and 5 of [ADR-0030](0030-virtio-gpu.md): the display reports which framebuffer it shows and, for
    Windows, the engine checks it twice a second once the GPU drew in the boot, whoever looks; the app's drivers reach
    machines made before them;
  - point 2 of [ADR-0014](0014-machine-bundles.md): `config.json` has `windowsDrivers` and `windowsDriversUndone`;
  - points 1 and 3 of [ADR-0079](0079-snapshots-and-machine-settings.md): a snapshot's origin may be `beforeDrivers`,
    which retention counts as its own kind, its manifest holds the machine's driver record, and a revert takes it;
  - point 3 of [ADR-0094](0094-a-machines-first-start-on-another-version-saves-it-first.md): a start that saves the
    machine for a new version takes no second snapshot for its drivers;
  - [ADR-0040](0040-guest-agent-updates-itself.md): after an update and the clock, and before `agentConnected` and
    before it serves, the agent installs the app's driver set when the start asks for it;
  - [ADR-0071](0071-guest-programs-outlive-a-silent-agent.md): the pass's replies count as the agent's, so waits for
    the agent and the silence watch wait through it, within its 15 minutes of guest time;
  - [ADR-0043](0043-shared-folders.md): the pass stops `VirtioFsSvc`, updates `viofs` and `virtiofs.exe`, sets the
    service as the first logon does and starts it again;
  - [ADR-0088](0088-a-stopped-machines-disk-grows-and-its-guests-volume-with-it.md): a start's partition growth
    comes after the pass;
  - [ADR-0060](0060-stops-wait-for-windows-servicing.md): a stop screen on the ramfb is no display fall back, since
    its agent does not answer;
  - [ADR-0078](0078-network-start-and-readiness.md): a start's options also say `basicDisplay` and `installsDrivers`,
    which the audit trail records for a start sent directly and as a job
    ([ADR-0098](0098-osmatesd-keeps-a-chained-audit-trail-that-outlives-machines.md));
  - [ADR-0044](0044-display-follows-the-window.md) and [ADR-0064](0064-hypervisor-memory-and-suspend.md): a run on the
    basic display has no display resizing and saves no memory;
  - [ADR-0047](0047-library-window-and-machine-creator.md) and [ADR-0048](0048-the-machine-window.md): Start with
    Basic Display is Start's Option alternate, and the window's subtitle says Basic Display and Installing Windows
    Drivers;
  - point 3 of [ADR-0033](0033-clones-and-runs.md): a clone keeps its source's driver record, and a Windows clone's
    result says it needs a license of its own;
  - [ADR-0102](0102-what-a-guest-made-reaches-agents-marked-bounded-and-apart.md): `vm_snapshots` names the snapshot
    before new Windows drivers, and the `tools/list` sizes and digests change with it;
  - point 1 of [ADR-0055](0055-windows-suite-on-a-base-install.md): the suite has `windows-drivers`, `graphics`,
    `display-fallback` and `basic-display`, 74 steps in all, and `keyboard-bugcheck` and `servicing-stop` check that
    no fall back is reported.
  - Amended by [ADR-0117](0117-a-windows-machine-from-another-app-keeps-its-system-uuid.md): an imported machine has no
    driver record, so its first cold start takes the snapshot and the pass, and a pass that installs viogpudo on it
    sets the display once.
- Date: 2026-10-31
- Evidence: `WindowsDriverSetTests`, `WindowsAnswerFileTests.rendersTheDriverSetAsBefore`, `MachineConfigurationTests`,
  `AuditDetailTests.recordsAStartsBasicDisplayAndDrivers`, `DaemonRequestAuditTests`,
  `SnapshotOriginTests` (`prunesBeforeDriversSnapshotsBeyondKeepApartFromOtherKinds`),
  `VirtualMachineSpecTests`, `VirtualMachineEventTests`, `MachineLibraryTests` (the record at a creation, a clone, a
  revert and a pass), `VirtualMachineSupervisorDriverTests`, `RunnerWindowsDriversTests`,
  `VirtualMachineRunnerDisplayTests` (the fall back, the recovery and the basic display), `AgentGateTests`,
  `WindowsDriverFolderTests`, `MachineDisplayTests` (the source and its check without a reader),
  `HypervisorMachineBasicDisplayTests`, `MachineCommandsTests`, `LibraryModelTests`,
  `VirtualMachineToolboxWindowsDriverTests`, `WindowsSuitePlanTests`. The
  measurements below come from two clones of `winbase-9177af7` on main f057865, one guest at a time. To come, in the
  group run after the merge: `IntegrationTests.Windows` (`windows-drivers`, `graphics`, `display-fallback`,
  `basic-display`, `keyboard-bugcheck`, `snapshot-revert`, `clone`, `moved-bundle`) on a clone of the base, twice,
  `install`, `first-desktop` and `servicing-stop` from the ISO, and `IntegrationTests.Update`
  (`suspendsAWindowsCloneAcrossABuild`) with the update variant and the base.

## Context

- A Windows machine gets virtio-win 0.1.302's `viogpudo`, `netkvm` and `viofs` with `virtiofs.exe`, and WinFsp 2.1,
  at its first logon from its answer disc
  ([ADR-0115](0115-a-windows-iso-is-read-before-its-copy-and-installs-the-edition-region-keyboards-and-zone-chosen.md)),
  and nothing installs drivers after that. The app's files are pinned by SHA-256 in `WindowsDriver` and
  `WindowsInstaller`. A release with newer drivers would reach new machines only.
- Windows announces no driver change before the package is in its driver store. `CM_NOTIFY_ACTION`'s query-remove
  reaches only a program with a handle on the device, and Microsoft says it may not come at all. Windows Update installs
  on its own schedule. Only changes OSMates makes are known before they start, which is the trigger the owner chose.
- `pnputil /add-driver <inf> /install` answers 0 (installed), 259 (no device, or the device already has a better or
  newer driver), 3010 (installed, a restart finishes it); Microsoft asks for one INF per call to get actionable
  values. `msiexec` answers 0, 1603, 1618 (another installation runs), 1638 (another version is installed) and 3010.
  `sc.exe stop` and `start` return once the control is sent, before the service has stopped or started.
- A start that saves a machine for a new version of OSMates already takes its snapshot in `startMachine`, of the
  stopped machine, before the worker launches
  ([ADR-0094](0094-a-machines-first-start-on-another-version-saves-it-first.md)). A guest step at the next start already
  goes from `config.json` to the spec, to the worker once the agent answers, and back as an event that the library
  records; a snapshot holds that state, and a revert takes it
  ([ADR-0088](0088-a-stopped-machines-disk-grows-and-its-guests-volume-with-it.md)).
- A machine's first start, a clone's included, restarts Windows once after the agent first answers
  ([ADR-0055](0055-windows-suite-on-a-base-install.md) point 1); measured below, 12.5 to 13 seconds after it.
- Microsoft's Basic Display driver is used when the IHV driver isn't present, isn't working or is disabled, and while
  a new IHV driver is being installed. On UEFI it inherits the boot framebuffer, here the ramfb, and changes no mode:
  EDK2's ramfb offers 1024x768 at most. It always comes with Basic Render, which is WARP.
  `viogpudo` starts on demand with `SERVICE_ERROR_IGNORE`, so a driver that fails to load does not stop the boot.
- The display shows the ramfb again when its pixels change after the GPU was quiet for a second (ADR-0030 point 4).
  That rule ran only when something read the display: the window while it is visible, a screenshot, a wait, input
  or a recording. Nothing told anyone that the GPU stopped. Windows' stop screen is drawn on the ramfb too, and the
  reset reads it as `stopCodeShown` ([ADR-0060](0060-stops-wait-for-windows-servicing.md)).
- WARP runs Direct3D 11 to feature level 11_1 and Direct3D 12 at 12_0 and 12_1, in ARM64X binaries for native and
  emulated processes. Microsoft: "Direct3D 9 and older components can only run on WARP when the Microsoft Basic
  Display Adapter is present, meaning that no GPU is present in the system." Whether a display-only `viogpudo`
  counts as a GPU was not documented.
- Windows on Arm has no OpenGL driver here. Microsoft's OpenCL, OpenGL and Vulkan Compatibility Pack maps OpenGL onto
  Direct3D 12 for systems without a native driver, from the Microsoft Store. Windows' `opengl32.dll` loader is ARM64X;
  whether the pack served an emulated x64 process was not documented.
- Chromium blocks GPU features for vendor `0x1414` on Windows, with WARP as its Direct3D 11 fallback. Its
  `SystemInfo.getInfo` answers on the browser target only, which WebView2 offers when started with
  `--remote-debugging-port`.
- Activation: the answer file installs the edition with Microsoft's setup key, a KMS client key for Pro, which
  activates only against a KMS host, or with the person's key (ADR-0115), so Windows stays unactivated until a key the
  person gives activates it. Microsoft: a digital license "associates itself with your device's hardware", a
  significant change "such as replacing your motherboard" may need the troubleshooter, and "A unique license is
  required for each instance of Windows 11 Pro, either on hardware or in a virtual machine." Microsoft does not
  publish what activation's hardware ID covers.
- What Windows sees of a machine: the SMBIOS UUID is the machine's identifier, and the SMBIOS serial numbers and the
  disks' namespace IDs derive from it ([ADR-0039](0039-hypervisor-smbios.md)); each disk's NVMe serial is fixed,
  `OSMATES1` for the first; the processor is fixed when the machine is made
  ([ADR-0096](0096-a-machine-on-the-engine-keeps-the-processor-it-was-made-with.md)); the VM Generation ID changes at a
  revert, a clone and on another volume ([ADR-0064](0064-hypervisor-memory-and-suspend.md)); a clone gets a new
  identifier and MAC address and copies the disk and the TPM state ([ADR-0033](0033-clones-and-runs.md)).
- Measured on two clones of `winbase-9177af7`, Windows 11 Pro 26H2 build 26300.9457, 4 CPUs, 8 GiB, 2880x1800 at
  scale 2, with main f057865's osmatesd and CLI, the steps by hand through `vm exec` as LocalSystem:

  | What | Result |
  |---|---|
  | `pnputil /disable-device` on the GPU | Windows on the ramfb 2.7 s after the command, 1.4 s after pnputil returned, the agent answering every poll; back on the GPU 4.4 s after `/enable-device`. Basic Display's desktop is 800x600 at 192 DPI in the ramfb's 1024x768 |
  | `shutdown /r`, `shutdown /s`, `vm stop`, cold boot | No ramfb before the reset or power-off: `shutdown /r` drew on the GPU until 8.1 s, reset at 8.4 s, the agent silent from 3 s; `shutdown /s` at the login screen on the GPU until 2.4 s, off at 2.7 s; a first start's own restart 12.5 s after the agent's first answer, on the GPU until the reset; a cold boot shows the firmware's ramfb about 4 s before `viogpudo` draws |
  | Stop screen (CrashOnCtrlScroll) | On the ramfb 1.7 to 2.8 s before the reset, first seen 0.7 s after the last GPU frame, MANUALLY_INITIATED_CRASH (0xE2) at 0%; the agent silent from the crash until after the reboot |
  | Driver pass of the set on a machine that has it | `viogpudo`, `netkvm`, `viofs` 259 each, 0.6 to 0.9 s; WinFsp 0 (MsiInstaller 1035, reconfigured, 2.3 s); `virtiofs.exe` unchanged; `VirtioFsSvc` stopped in 0.1 s and started in 0.07 s, its share unreadable while stopped; 50 s in all through the CLI, 13 files copied in 7.2 s |
  | DXGI adapters | Microsoft Basic Render Driver `1414:008C`, three times, one of them `DXGI_ADAPTER_FLAG_SOFTWARE`; `viogpudo` is no DXGI adapter. dxdiag lists Red Hat VirtIO GPU DOD controller (Display-Only Device) and Microsoft Basic Display Driver |
  | Direct3D 9Ex, HAL | With `viogpudo`: created with hardware vertex processing on Basic Render Driver (`d3d10warp.dll`); with the GPU disabled: created the same way |
  | Direct3D 11 | Created at feature level 12_1 on Basic Render Driver |
  | Direct3D 12 | Created at feature level 12_1, 12_2 not offered; its swap chain presents |
  | `dxdiag /x` | Red Hat VirtIO GPU DOD controller, QEMU VIRTIO GPU, Display-Only Device, `viogpudo.sys` 100.103.104.30200, WDDM 1.3, DDI 12, feature levels 12_1 to 9_1, 2880 x 1800 at 64 Hz, D3D enabled; Microsoft Basic Display Driver, `basicdisplay.sys` 10.0.26100.8521 |
  | WPF and WebView2 | Render tier 2; WebView2 156.0.4314.50 with SDK 1.0.4314.35: WebGL 1.0 on `ANGLE (Microsoft, Microsoft Basic Render Driver (0x0000008C) Direct3D11 vs_5_0 ps_5_0, D3D11)`, no hang; WebGPU without an adapter; the browser target lists `1414:008C` three times, display type `ANGLE_D3D11_WARP` |
  | Edge `edge://gpu` | Edge 156.0.4314.50: compositing, rasterization and canvas software only; WebGL software only, working on the same ANGLE renderer; WebGPU software only, `requestAdapter` null; GPU0 `1414:008C` |
  | OpenGL, x64 program, before the pack | 1.1.0, GDI Generic, Microsoft Corporation, from `OPENGL32.dll`; no `wglCreateContextAttribsARB` |
  | OpenGL, Arm64 program, before the pack | 1.1.0, GDI Generic, Microsoft Corporation, from `OPENGL32.dll`; no `wglCreateContextAttribsARB` |
  | Compatibility Pack from the Store | winget 1.11.510: `list --id 9NQPSL29BFFF` none; `install --source msstore --silent` 0 in 38 s, Microsoft.D3DMappingLayers 1.2608.3.0 Arm64; `uninstall` 0 in 4 s |
  | OpenGL, x64 program, with the pack | 4.6 Core Profile Mesa 26.3.0-devel on `D3D12 (Microsoft Basic Render Driver)`, GLSL 4.60, from `D3DMappingLayers\x64\OpenGLOn12.dll` |
  | OpenGL, Arm64 program, with the pack | 4.6 Core Profile Mesa 26.3.0-devel on `D3D12 (Microsoft Basic Render Driver)`, GLSL 4.60, from `D3DMappingLayers\arm64\OpenGLOn12.dll` |
  | `LicenseStatus` and `ClientMachineID` | One row, 5 (Notification), VOLUME_KMSCLIENT, key ending T83GX, CMID `6728a1d5-0b69-4b9e-96b1-e43a78d0f903`; a clone of the clone: 5 and the same CMID, another UUID, the same computer name. Across a revert and a move: the group run |

- `vm exec` without `--json` exits with the program's code modulo 256, so pnputil's 259 shows as 3; the agent's result
  carries 259 and 3010 whole. msiexec of the installed WinFsp 2.1.25156 answers 0 after a reconfigure, not 1638.

## Decision

1. **What triggers a snapshot.** A change OSMates makes to a guest's drivers: the app's driver set reaching a
   machine whose record names another, and a start the person asks to install it. Changes Windows Update or the
   person make are not triggers. The snapshots before agent sessions and reverts, Windows' own Roll Back Driver, the
   fallback below and a start on the basic display cover them.
2. **The driver set.** `WindowsDriverSet.current` is what the first logon installs, named "virtio-win 0.1.302 and
   WinFsp 2.1", in one ordered list of steps, the first logon's order: `viogpudo`, `netkvm`, `viofs`, WinFsp, then the
   shares' service (`virtiofs.exe`, its two registry values, its service and its failure actions). Its id is the first
   16 hex digits of the SHA-256 of its sorted `<folder>/<file> <sha256>` lines and the service's settings. A newer
   release of either project in `ThirdParty` is a new set. The answer file renders the steps from its disc, so the disc
   and the Windows test base stay as they are, byte for byte.
3. **The record.** `config.json` has `windowsDrivers`: the set's id and name, its date, the snapshot taken before it
   and each step's outcome and exit code. A creation writes it with no snapshot and no results. A machine without one
   has an unknown set. A snapshot's manifest holds the machine's record; a revert and a clone of the snapshot take it.
   A revert that takes the app's set away writes `windowsDriversUndone` with that set's id, and one that brings it back
   clears it. A clone of a machine copies both. No migration: no record means unknown.
4. **When a start installs it.** A library Windows machine on the engine that is not ephemeral, at a start that boots
   its disk rather than its saved memory and has its virtio GPU, when the record names another set or none and the
   app's set is not the one undone, or when the start's `installsDrivers` asks. A resume, a revert that boots, a start
   on the basic display and a throwaway run install nothing; a spec file cannot ask for it.
5. **Snapshot first.** In `startMachine`, after the start's refusals and after ADR-0094's snapshot, before the worker
   launches. A start that took ADR-0094's snapshot uses it. Otherwise it takes one through
   `takeSnapshot(of:origin:includingMemory:)`, of the stopped machine, disk only, origin `beforeDrivers(set:at:)`,
   named "Before Windows drivers <set name>, <date and minute>", and retention keeps `keep` of that kind. As after
   ADR-0094's snapshot, the start then refuses a busy machine again, reads it again and decides again whether the
   pass is due, since a revert takes no turn. When the snapshot fails, an automatic start goes on without the drivers
   and records `windowsDriversNotInstalled` with the reason; a start that asked for them is refused with the reason,
   as ADR-0094's is. The spec then carries `windowsDriverPass` with the set and the snapshot. Until
   `IntegrationTests.Update` runs with the update variant and the Windows base, the reuse of ADR-0094's snapshot is
   proven by `VirtualMachineSupervisorDriverTests` only.
6. **The pass.** The worker runs it at the agent's hand-out, after ADR-0040's update and the clock, before
   `agentConnected` and before the agent serves. Meanwhile the agent is `installingDrivers`: guest requests and waits
   for the agent wait for it as they wait for an update, its replies count against the agent's silence, so
   `vm start --wait agent`, `vm_start` and the start job return after it; the clipboard and the shares' replay answer
   that the agent is installing drivers; the window's subtitle says Installing Windows Drivers. It runs as LocalSystem
   through the agent's process requests, every program by its full path under `C:\Windows\System32` with `SystemRoot`,
   `windir` and `PATH` set to the system's folders, each within 5 minutes, the pass within 15 minutes of guest time:
   - the set's files go to `C:\Program Files\OSMates\Drivers\<set id>\<folder>\`, made with `mkdir`, where only
     Administrators, SYSTEM and TrustedInstaller write; each file's SHA-256 is read back before anything runs;
   - `pnputil.exe /add-driver <inf> /install` for `viogpudo`, `netkvm` and `viofs`, one INF a call, with
     `VirtioFsSvc` stopped, and its stop waited for up to 30 seconds, before `viofs`; the waits are Windows
     PowerShell scripts sent as `-EncodedCommand`, as `GuestCommand.powerShell` sends its own, which write their
     reason as UTF-8 rather than in the console's code page;
   - `msiexec.exe /i <msi> /qn /norestart` for WinFsp, tried again every 15 seconds for 2 minutes while another
     installation runs;
   - `virtiofs.exe` is copied over the installed one only when their SHA-256 differ; the registry values,
     `sc.exe config` (or `create` when the service is missing) and `sc.exe failure` are set; `VirtioFsSvc` starts,
     waited for up to 30 seconds;
   - each file is deleted by name and each folder removed without `/s`, deepest first.

   A pass that ends early still starts `VirtioFsSvc` again and deletes what it staged, past the 15 minutes too. A stop
   or a cut skips that: Windows starts the service at its next boot, and the next pass deletes the files.

   Results: `pnputil` 0 installed, 259 kept (staged when the run has no device for that driver), 3010 and 1641
   installed once Windows restarts; `msiexec` 0 done, 1638 kept, 3010 and 1641 done once Windows restarts, 1618 not
   run; anything else failed, with the code and the first KiB of the tool's output as the guest's words. OSMates never
   restarts Windows for it. A pass cut by a guest restart or a lost connection runs again at the next hand-out of that
   run, once, which a first start's restart needs; a finished pass never runs again in the run.
7. **After the pass.** `windowsDriversInstalling(set:snapshot:)` at its start and `windowsDriversInstalled` with each
   result at its end; the library writes the record and clears `windowsDriversUndone` in the machine's settings turn.
   A pass that 1618, the 15 minutes, a second cut, a lost agent or a stop ended records `windowsDriversNotInstalled`
   and no record, so the next cold start tries again with a snapshot of its own. A failed step still writes the
   record: a set is offered once, and `vm info` says what failed. When `viogpudo` was installed and the GPU does not
   show within 30 seconds, the event says Windows shows its basic display and names the snapshot that undoes the pass.
8. **On request.** `osmates vm start <vm> --install-drivers` installs the set at that cold start whatever the record
   says. It is refused for a machine on Virtualization.framework, a system other than Windows, an ephemeral machine,
   a spec file, a suspended machine and a start on the basic display, with the reason. No MCP parameter; an agent's
   session asking for it is refused. A set a revert undid installs this way only.
9. **The display's source.** `DisplayState.source` is `firmware` or `gpu` on the engine, nil on
   Virtualization.framework. For a Windows guest with its GPU, `HypervisorMachine` runs `MachineDisplay.checkSource()`
   every 500 ms, whoever reads the display; it reports nothing until the GPU drew in the current boot, then `gpu` once.
   The check runs ADR-0030's ramfb rule alone, without keeping a frame or starting an epoch. Once the GPU has drawn in
   a boot, the ramfb shown for 2 seconds without a reset is reported as `firmware`, and the GPU drawing again as
   `gpu`. A reset and a ramfb configure start the boot's state over and drop a pending report. A restore takes the
   boot's state from the restored GPU and what shows, so the saved state's format stays.
10. **Fall back and recovery.** A `firmware` report waits for the agent: once a heartbeat sent after it is answered,
    the runner records `displayFellBack(reason:)` ("the virtio GPU stopped presenting; Windows shows its basic display
    on the firmware framebuffer"). A reset, the runner stopping the machine or a `gpu` report drops it; a pass holds
    it, and the reports that come during the pass, until the pass ends. A stop screen therefore stays ADR-0060's
    `stopCodeShown`: its agent never answers, though it shows on the ramfb for up to 2.8 seconds, which can pass the
    2-second delay. A `gpu` report after a recorded fall back records `displayRecovered`, also after the login
    screen's fall back below, since the GPU's first frame of a boot is reported. At the first login screen or sign-in
    of a boot on a machine with a GPU, when the display still shows the firmware framebuffer 10 seconds later and the
    engine reported no fall back, the runner records `displayFellBack` once a boot with "the virtio GPU's driver did
    not start in this boot". `vm info` says the display is on the firmware framebuffer, and the window's subtitle says
    Basic Display.
11. **A start on the basic display.** `StartOptions.basicDisplay` starts a Windows machine on the engine once without
    its virtio GPU, as a PC with its graphics card out: the ramfb stays, the GPU's slot is empty and the other devices
    keep their slots, so Windows keeps their instances. The frame, screenshots and input are the ramfb's 1024x768. On
    the fall back above Windows' desktop measured 800x600, scaled into that frame; this boot's desktop size is not
    measured until the `basic-display` step records it. The run has no display resizing, so `vm resize` is refused
    with its reason, it saves no memory, so suspend and memory snapshots are refused and a quit shuts it down, and it
    installs no drivers. Restarts in the run stay without the GPU; the next start has it. `vm info` and the subtitle
    say Basic Display. Surfaces: `osmates vm start <vm> --basic-display`, and Start with Basic Display
    (Option-Command-R), Start's Option alternate in the library's and the machine window's Machine menus, for stopped
    Windows machines. `--basic-display` is refused with a spec file, which sets `basicDisplay` itself. The start is
    refused for Virtualization.framework, a system other than Windows, a suspended machine and with
    `--install-drivers`; an ephemeral machine may start on it. No MCP parameter.
12. **Direct3D and OpenGL (WG-10).** Measured, not assumed, through the agent on the account's desktop:
    `graphics-probe` (Arm64) lists the DXGI adapters and makes a Direct3D 9Ex, 11 and 12 device, each clearing a window
    of its own colour; `dxdiag /whql:off /x`; a WPF window with WebView2 on a probe page and Edge with `edge://gpu`,
    both read on the DevTools Protocol's browser target; `gl-probe`, built for x64 and Arm64, reads `GL_VERSION`,
    `GL_RENDERER` and the module that serves OpenGL, before and after Microsoft's Compatibility Pack is installed from
    the Store in that machine, which the step removes before and after. Every Direct3D version runs on WARP with
    `viogpudo` bound, and Microsoft's OpenGL on Direct3D 12 reaches x64 and Arm64 programs alike. WebGPU has no adapter
    in Edge and WebView2, and OpenGL is GDI's 1.1 until the pack is installed: known issues, the first until GP-02.
13. **No activation (WG-12).** OSMates runs no activation: it never runs `slmgr`, sets no KMS host, never rearms,
    calls no method of the licensing classes, and has no agent method or MCP tool for it. The answer file's
    `changepk` at the first sign-in gives an edition installed as Pro its public setup key (ADR-0115), which activates
    nothing. Windows activates itself with a key the person enters, as on any PC.
14. **What each change does.** OSMates never changes an existing machine's UUID, SMBIOS serials, MAC address or
    processor.
    - Restart, shut down, start: nothing changes.
    - Revert: the disk, the firmware's variables and the TPM state are the snapshot's, and so is the activation state;
      the hardware stays, and the VM Generation ID changes.
    - Moving the bundle on its volume: nothing changes. To another volume: the VM Generation ID changes.
    - Another Mac: the processor stays; its caches and features follow the Mac.
    - More or fewer CPUs or memory: SMBIOS' processor and memory structures change.
    - A clone: a new UUID, SMBIOS serials, MAC address, disk namespace IDs and VM Generation ID, and the source's disk,
      NVMe serial, TPM state, computer name and KMS client machine ID. Windows sees another PC, which needs a license
      of its own.
15. **Surfaces of activation.** The guide's Windows page and FAQ say the above with Microsoft's words and links, and
    what was not proven. `vm clone` and `vm_clone` of a Windows machine add "Windows sees the clone as another PC,
    which needs a license of its own." `vm info` shows no activation state: OSMates does not manage it. The suite
    reads Windows' own license row and client machine ID across a revert, a move and in a clone, and changes nothing.
16. **Layers.** Domain: `WindowsDriverSet`, `WindowsDriverRecord`, `WindowsDriverPass`, `SnapshotOrigin.beforeDrivers`,
    `DisplaySource`, `StartOptions.basicDisplay` and `installsDrivers`, `VirtualMachineSpec.basicDisplay`, a spec file
    field, and `windowsDriverPass`, which a spec file may not set, the events. Application: `startMachine` plans and
    snapshots; `RunnerWindowsDrivers` runs the pass through the port `WindowsDriverFiles`, which `WindowsDriverFolder`
    in `OSMatesStorage` implements over the app's `Resources/WindowsDrivers`; `RunnerDisplayFallBack` judges the
    engine's reports; `MachineLibrary` records. Engine: `MachineDisplay` and `HypervisorMachine`.

## Not chosen

- A snapshot when Windows Update or the person changes a driver: nothing announces it before the package is staged.
- A flushed snapshot of the running machine at the agent's first answer: the start's snapshot of the stopped machine
  is whole without the guest, ADR-0094 takes one there already, and a pass held by the snapshot would hold the agent.
- Groups of drivers installed separately: a set changes with a release, and each step keeps what is current.
- Tools by bare name: as LocalSystem a name searches `PATH` first, which a folder Users can write would turn into
  their program.
- `sc.exe stop` and `start` for the shares' service: they return before the service stops, which races `viofs` and the
  copy of `virtiofs.exe`.
- Turning on System Restore in the guest: it is the person's setting.
- Starting without the snapshot when the person asked for the drivers: the owner's rule for undo points.
- A fall back reported from the framebuffer alone: Windows' stop screen draws there too, for up to 2.8 seconds, which
  can pass the 2-second delay.
- Showing the ramfb from a View menu: Windows keeps the ramfb's monitor inactive while the GPU works, so it would
  show a stale image.
- A persistent "no GPU" setting: forgotten, it leaves a machine at 1024x768.
- Saving a basic display run's memory: its saved devices lack the GPU, which every suspension, revert and return after
  an update would have to carry, as `withoutNetwork` does, for a recovery run.
- A lower scale for the basic display run: Windows applies a scale from the next sign-in, which would be the next
  normal run's.
- A menu item that installs an undone set: a revert to a snapshot older than the set is rare, and the CLI covers it.
- An activation status in `vm info`, or reading it for the person: OSMates does not manage activation.
- Carrying the offline installation ID in the tests: Microsoft documents it for phone activation only.

## Consequences

- A release with new drivers brings them to every Windows machine at its next cold start, after a snapshot, once.
  Windows drivers changed by anyone else get no snapshot of their own.
- Every Windows machine made before this change has no record and runs the pass at its next cold start; the clones of
  the Windows base do it until the base is made again. On a machine's first start the restart that follows the
  agent's first answer usually cuts it once, and the next hand-out finishes it.
- A pass restarts the display and network devices for a moment and stops the shares' service while it runs, usually
  at the login screen, and the start returns that much later, about a minute. A tool that answers 3010 leaves the old
  driver working until Windows restarts.
- A machine whose `viogpudo` fails still shows Windows in the ramfb's 1024x768 frame, and says so once its agent
  answers. At scale 2
  that is 512 x 384 points; the basic display start is meant for `vm exec`, a revert or the login screen.
- The ramfb is compared twice a second while the GPU shows, for every Windows machine on the engine, watched or not.
- A memory snapshot of a machine whose engine cannot save its memory now fails as `memoryNotSaved` before the hold,
  which an automatic snapshot turns into one of the disks.
- The Direct3D and OpenGL results hold for build 26300 and the Edge and pack versions measured; a later Windows,
  Edge or pack can change them, which the `graphics` step shows.
- Whether an activated Windows stays activated across a revert and a move is proven only on an activated machine,
  which the Integrate stage does not have; another Mac, another volume, KMS renewal and retail and MAK keys are not
  tested.
- A clone shares its source's TPM state, NVMe serial `OSMATES1` and KMS client machine ID, which a KMS host counts
  as one client. None is an activation input Microsoft names, and changing them would cost BitLocker recovery on
  clones and a disk Windows sees anew.
