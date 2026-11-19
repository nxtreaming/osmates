# Bridged networking probe

Whether a machine can be bridged onto the Mac's network without an entitlement Apple must grant
([ADR-0209](../../../docs/adr/0209-bridged-networks-without-root.md)). It is evidence, not product code. Its results
are in the ADR.

| File | Use |
|---|---|
| `Shared.swift` | the names, the request and frame checks, the MSS clamp, the datagram socket pair, a bridged vmnet interface and the relay between them |
| `probe/main.swift` | `bridged-probe`, the main program of `BridgedProbe.app`: opens a bridged interface itself, as a worker would, or asks the helper for one; moves frames; boots the throughput rows' guest |
| `helper/main.swift` | `bridged-helper`, the fallback: a launch daemon that opens bridged interfaces as root for the probe |
| `com.osmates.probe.bridged.helper.plist` | the helper's launchd property list, for `SMAppService.daemon(plistName:)` |
| `Info.plist`, `probe.entitlements` | the app's, with `com.apple.security.virtualization` only |
| `build.sh` | `build.sh [identity] [output folder]` builds `.build/bridged-probe/BridgedProbe.app`; the default identity `-` signs ad hoc |
| `throughput.sh` | `throughput.sh <work dir> <interface> [LAN peer]`: a Debian 13 guest's iperf3 on each row |

## Without root

These need no administrator and change no setting of the Mac:

```sh
sh scripts/probes/bridged-helper/build.sh
APP=.build/bridged-probe/BridgedProbe.app
$APP/Contents/Helpers/bridged-helper check       # the request, frame and clamp checks, exits 1 on a surprise
$APP/Contents/Helpers/bridged-helper try en0     # no entitlement
$APP/Contents/MacOS/bridged-probe try en0        # com.apple.security.virtualization only
$APP/Contents/MacOS/bridged-probe try en0 --allocate
$APP/Contents/MacOS/bridged-probe try en0 --offloads
$APP/Contents/MacOS/bridged-probe frames en0
$APP/Contents/MacOS/bridged-probe frames en0 --allocate
```

`try` starts one interface, prints vmnet's status and parameters, and stops it. It refuses an interface outside
`vmnet_copy_shared_interface_list` unless `--unlisted` is given: vmnet never answered for one. `frames` puts a client of
its own on the interface: ARP probes for the Mac and the default router, a lease from the network's DHCP (released at
the end), echoes to the router in small, 1506-byte and 1514-byte frames, echoes to the Mac, and 10 frames from another
MAC, which the relay must drop. It prints the relay's counts.

## A guest, one at a time

`throughput.sh` boots the Debian 13 cloud image, checked against Debian's SHA512SUMS, once a row, each on an APFS clone
of the disk, with a NoCloud seed that installs iperf3 and runs it against the Mac and the peer, three runs of 10 s each
way. The rows are `nat` (a shared vmnet network on `VZVmnetNetworkDeviceAttachment`, as open runs have it), `nat-relay`
(the same network relayed through a file handle, as filtered runs have it), `bridged` (the probe's own bridged interface
relayed through a file handle) and `bridged-helper` (the helper's socket, relayed by the probe, which clamps the MSS).
`ROWS` picks them; the default is the first three. It needs iperf3 for the Mac
(`make .cache/test-tools/bench/macos/iperf3`) and about 4 GB free, and writes `samples.csv` and `summary.txt` in the
work folder. If the Mac's firewall asks whether iperf3 may accept connections, allow it.

On the bridged rows the guest then listens with `iperf3 -s -1`, once for the Mac and once for the peer, and the script
connects from each for 3 s (direction `inbound` in `samples.csv`). The peer's connection and its ARP entry for the
guest, compared with the guest's MAC and the interface's, go through `ssh "$PEER_SSH"`, with `iperf3` on the peer's
path or at `PEER_IPERF`. Each row's `inbound.log` has the results; without `PEER_SSH` only the Mac connects.

```sh
PEER_SSH=<user@peer> sh scripts/probes/bridged-helper/throughput.sh .build/bridged-throughput en0 <address of another device running iperf3 -s>
```

## The root helper, for an administrator

The fallback needs an Apple-issued identity on both programs (`security find-identity -v -p codesigning` lists them),
`sudo` once, and an approval in System Settings. None of it is needed while `bridged-probe try` succeeds.

```sh
sh scripts/probes/bridged-helper/build.sh "<identity>"
sudo .build/bridged-probe/BridgedProbe.app/Contents/Helpers/bridged-helper try en0   # root, no entitlement
$APP/Contents/MacOS/bridged-probe register    # then switch BridgedProbe on in General > Login Items & Extensions
$APP/Contents/MacOS/bridged-probe status      # enabled
$APP/Contents/MacOS/bridged-probe frames en0 --helper
$APP/Contents/MacOS/bridged-probe refusals en0
ROWS=bridged-helper sh scripts/probes/bridged-helper/throughput.sh .build/bridged-throughput en0 <peer>
$APP/Contents/MacOS/bridged-probe unregister
```

`refusals` sends requests the helper must refuse (an interface vmnet does not list, a multicast or vendor MAC, a fourth
key, another operation, a number), then opens twice in one session and with a MAC another session holds.
`log show --last 10m --predicate 'subsystem == "com.osmates.probe.bridged"'` shows the helper's side.
