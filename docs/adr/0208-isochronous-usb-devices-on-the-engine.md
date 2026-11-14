---
status: proposed
date: 2026-11-14
---

# ADR-0208: The engine streams each isochronous endpoint of a device of the Mac's through a bounded ring, at the Mac's frames

## Context

[ADR-0192](0192-usb-devices-of-the-mac-on-the-engine.md) point 8 had the engine refuse a device with isochronous
endpoints before it opened it: IOUSBHost moves isochronous data at the Mac controller's frame numbers, while the guest's
schedule runs on its own counter, which stands still while the machine is held
([ADR-0099](0099-engine-uses-usb-audio.md) point 7). Cameras, microphones and headsets were refused, and so was every
USB Bluetooth adapter.

IOUSBHost documents isochronous I/O on `IOUSBHostPipe`:

- `enqueueIORequestWithData:transactionList:transactionListCount:firstFrameNumber:options:error:completionHandler:`
  (macOS 12) takes a buffer and an array of `IOUSBHostIsochronousTransaction`, "a single frame or microframe" each,
  with its `requestCount` and `offset`; the completion runs once for the transfer, after IOUSBHost wrote each
  transaction's `status` and `completeCount`. The frame-list variant is deprecated in its favour. Apple does not say
  whether a transaction of a high-speed endpoint every 2 or 4 microframes is a microframe or a service interval.
- `firstFrameNumber` is the frame the transfer begins on; `frameNumberWithTime:` of `IOUSBHostObject` gives the Mac
  controller's frame now, "most useful for scheduling future isochronous requests". 0 starts "on the next available
  frame (XHCI only)".
- A periodic pipe reserves the bus's bandwidth when it is created, from the endpoint's descriptors. IOKit names an
  isochronous request too far in the past or the future (`kIOReturnIsoTooOld`, `kIOReturnIsoTooNew`).

QEMU's usb-host passes isochronous endpoints through with libusb: each endpoint has a ring of transfers (`isobufs`, 4
by default) of packets (`isobsize`, 32), in queues of unused, in flight and completed ones. The guest's packets copy
from completed transfers or into unused ones, and the transfers go to the host at its next frames: the guest's frame
index never meets the host's. An OUT stream waits until half its buffers are filled; an empty IN ring copies nothing and
a full OUT one drops the guest's packet, and neither tells the guest.

The engine's xHCI already runs isochronous TDs for OSMates Audio (ADR-0099 points 4 to 6): it judges each TD at its
doorbell, moves its packet at its time on the `xHCI isochronous` thread with the controller's lock held, reports Missed
Service, Ring Underrun and Ring Overrun, and bounds what a guest can make it do. A device declares the isochronous
endpoints of its current alternate settings, and only those take isochronous TDs.

A USB Bluetooth adapter is a device of class `E0/01/01` (Bluetooth Core 5.4, Vol 4, Part B): HCI commands on the
control endpoint, events on an interrupt IN endpoint and ACL data on bulk endpoints in interface 0, and voice (SCO) on
isochronous endpoints in interface 1, whose alternate setting 0 reserves no bandwidth and whose others carry more voice
links. Linux's `btusb` and Windows' `BthUsb.sys` bind it. Keyboards, mice, Bluetooth LE devices and A2DP music go over
HCI and ACL; a headset's calls switch interface 1 to an alternate setting above 0 and stream over its isochronous
endpoints.

## Decision

1. **Declared endpoints.** A device of the Mac's declares the isochronous endpoints of its current alternate settings
   that move bytes, by their descriptors, whose bInterval and SuperSpeed companions the descriptor parser now reads: the
   interval, 2^(bInterval-1) frames at full speed and microframes above, at most 2^15 microframes; the bytes a service
   interval, its packet size at full speed, times its transactions at high speed, or its SuperSpeed or SuperSpeedPlus
   companion's bytes. An endpoint of no bytes, as alternate setting 0 of a voice or video streaming interface has, gets
   no pipe and is not declared: the guest's TDs on it end with TRB Error, as on any endpoint a device does not declare
   (ADR-0099 point 5). Neither is an endpoint of more than 48 KiB an interval, SuperSpeed's most, which a notice line
   names. ADR-0099 point 5's bounds hold for these endpoints as for the audio device's: at most 8 TRBs and one service
   interval's bytes a TD, 896 judged TDs an endpoint, 1024 TRBs judged and 1024 moved a wake.
2. **A ring an endpoint.** Each declared endpoint has its pipe and a ring of packets. A transfer of the Mac's covers a
   frame's service intervals, one transaction each, or one interval when that is longer; transfers for 8 frames are in
   flight, at least 2; the ring holds 16 frames' packets, at least 4 intervals'. The guest's TD and the Mac's transfers
   meet only in the ring: a TD takes the oldest packet, or gives the newest, whatever frame it came in or goes out in.
   That a transaction of an endpoint every 2 or 4 microframes is its service interval, as xHCI's Isoch TD is, is this
   ADR's assumption, not Apple's documentation.
3. **Frames.** The stream starts at the guest's first TD on the endpoint, an OUT one once 2 frames' packets wait, 3
   frames after the Mac's frame now (`frameNumberWithTime:`), and goes on from the frame after the last transfer. A
   completion enqueues the next transfer. When the Mac's frame passed the next transfer's, as after a late completion,
   or the next transfer's lies further ahead than 3 frames and one transfer more than are in flight, as after the Mac's
   controller reset, the stream goes on 3 frames after the Mac's frame now. A start never overlaps transfers still in
   flight.
4. **IN.** Each interval the Mac read joins the ring; past its capacity the oldest packet goes. A TD takes the oldest
   packet once the ring has held 2 frames' packets since it last ran dry. A TD that finds none, while the ring fills
   or after it ran dry, ends with Missed Service, as a TD whose time passed does (ADR-0099 point 4). An interval the
   Mac's bus failed, or a transfer that failed whole, ends its TDs with USB Transaction Error; a packet longer than its
   TD's room fills the TD and ends it with Isoch Buffer Overrun (xHCI 6.4.5). The endpoint goes on after each.
5. **OUT.** A TD's packet joins the ring, at most the endpoint's bytes, or ends with Missed Service when the ring is
   full. Each transfer takes the oldest packets when it is enqueued; an interval with none sends a zero-length packet.
   A transfer that fails reaches no TD: the guest's TDs completed when their packets joined the ring.
6. **Stops.** A stream stops after 256 of the Mac's frames without a TD of the guest's, or 4 of its intervals when
   those are longer, as while the machine is held or when a guest stops streaming but keeps its alternate setting;
   what waits in the ring goes, and the next TD starts it again. It stops too when the Mac gives no frame and nothing
   is left in flight. After 8 transfers fail whole in a row it stops until the guest has moved 64 frames' TDs. A
   device that left or an aborted pipe ends it. SET_CONFIGURATION, SET_INTERFACE, a port reset and the device's stop
   end the streams of the setting before; the Mac's stack aborts their transfers, whose completions start nothing,
   since a stream's number is never used again for the device's next one.
7. **Threads.** The guest's side runs where ADR-0099 point 6 moves TDs, with the controller's lock held, and touches
   only the ring. Every call to IOUSBHost, a stream's start and each next transfer, runs on the device's own queue,
   in order (ADR-0192 point 5). `USBHostPipe` gains `readIsochronous` and `writeIsochronous`, and `USBHostConnection`
   `currentFrame`; `IOUSBHostConnection` implements them with the transaction-list call and `frameNumberWithTime:`.
8. **Surfaces.** The engine takes devices with isochronous endpoints, and `USBRefusal.isochronous` goes. The listing's
   warning stays: a machine that does not run on the engine may refuse the device, and on the engine its video or
   sound can skip while the Mac is busy (ADR-0191 point 5).
9. **Bluetooth.** A USB Bluetooth adapter is a device like any other: the person gives it to OSMates in the Virtual
   Machine Accessories menu and attaches it to a Windows machine or a Linux machine on the engine, whose own stack
   drives it. Its voice interface stays at alternate setting 0, with nothing streaming, until a call. The Mac's
   Bluetooth stays the Mac's; a machine whose network access is limited, and an agent sandbox, refuse the adapter as a
   wireless controller (ADR-0086 decision 17), since a Bluetooth network (PAN) could carry traffic around the filter.

## Consequences

- Windows machines and Linux machines on the engine take USB cameras, microphones, headsets and Bluetooth adapters,
  with their own drivers.
- A stream adds the ring's wait: an IN packet waits 2 frames or more before its TD takes it, and an OUT packet waits
  for the transfers in flight, 8 frames, besides 2 frames of preroll.
- The Mac's bus clock and the guest's counter drift apart. The ring absorbs the difference until it is empty or full;
  then a TD misses or an IN packet goes, about once in 10,000 intervals at 100 ppm.
- What a stream holds is bounded by its descriptor, whatever the guest does: 16 frames of packets in the ring and 8 in
  flight, of 48 KiB at most each, 6 MiB in the ring at most for an endpoint each microframe.
- The isochronous thread wakes as often as the busiest endpoint's interval: a high-speed camera's every 125 µs.
  ADR-0099 point 5 still bounds each wake's work; its consequence of three TDs a millisecond held only for the audio
  device.
- A guest that sets a longer interval than the descriptor's in its endpoint context loses IN packets and sends
  zero-length OUT ones, since the Mac's pipe runs at the descriptor's. Linux and Windows use the descriptor's.
- A guest's driver learns of a packet lost to the clocks, as Missed Service, but not of an OUT packet the Mac's bus
  failed after its TD completed.
- Saved memory still never holds a device of the Mac's (ADR-0191 point 8).
- `usb-passthrough` drives isochronous TDs, the Mac's transfers and its frames, with a Bluetooth adapter's and a
  camera's configurations (ADR-0103).
- Not yet seen in a guest: a Bluetooth adapter, a webcam and a microphone of the Mac's on a Linux machine on the
  engine; an endpoint every 2 or 4 microframes; whether macOS keeps the Mac's own Bluetooth while a USB adapter is
  plugged in.

## Alternatives

- Mapping the guest's frames to the Mac's, a Frame ID TD at its frame of the Mac's: the guest's counter starts at
  Run/Stop and stands still while the machine is held, the two clocks drift, and each correction would turn into missed
  or late frames on the bus. ADR-0099 point 4 already judges Frame ID TDs against the guest's own MFINDEX.
- `firstFrameNumber` 0 for every transfer: IOUSBHost documents only that such a transfer starts at the next available
  frame, not how a run of them lines up; explicit frames are documented and checked.
- Rate matching as OSMates Audio has (ADR-0099 point 3): the engine does not know a device's format, a camera's
  payloads or a headset's voice coding, so it cannot resample; it can only keep or drop whole packets.
- A zero-length packet for an IN TD the ring has none for, as a device with nothing to send gives and as QEMU's guest
  sees: the guest's driver could not tell lost data from silence.
- Dropping the newest IN packet when the ring is full: the guest would get ever older data.
- Larger or unbounded rings: each frame they hold is a frame of delay for sound and video, and a device's descriptor
  would decide how much memory the worker takes.
- The frame-list API (`IOUSBHostIsochronousFrame`): deprecated in favour of transactions.
- Keeping ADR-0192 point 8's refusal: Bluetooth, cameras and USB sound devices would stay out of every Windows machine.

## Amendments

- [ADR-0192](0192-usb-devices-of-the-mac-on-the-engine.md) point 8: the engine passes isochronous devices through,
  each isochronous endpoint through a ring of its own, and refuses none for its endpoints; point 4: every IN reply,
  the device's own answers and forwarded ones, is at most its wLength, so a GET_INTERFACE of 0 bytes gets none.
- [ADR-0191](0191-usb-devices-of-the-mac-in-virtualization-machines.md) point 5 and its amendment by ADR-0192: the
  engine takes a device with isochronous endpoints; the warning says what it does there.
- [ADR-0099](0099-engine-uses-usb-audio.md) points 4 and 5: a device of the Mac's declares isochronous endpoints as the
  audio device does, and a packet its ring has none or no room for ends with Missed Service, a failed one with USB
  Transaction Error and an IN one past its TD's room with Isoch Buffer Overrun.
- [ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md) point 7: `usb-passthrough` drives isochronous streams.

Tests: `IsochronousStreamTests`, `USBPassthroughIsochronousTests`,
`XHCITests.reportsWhatTheDeviceMadeOfEachPacket`, `XHCITests.movesAPluggedDevicesIsochronousTDs`,
`XHCIHotPlugTests.attachesDevicesWithIsochronousEndpoints`,
`USBDescriptorsTests.readsTheBytesASuperSpeedEndpointMovesAnInterval`,
`USBPassthroughDeviceTests.cutsEveryReplyToItsLength`, `HypervisorFuzzTests` (`usb-passthrough`).
