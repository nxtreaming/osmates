---
status: accepted
date: 2026-10-06
---

# ADR-0002: Public, documented APIs and open standards only

## Context

Virtualization.framework has private SPI: `_VZVNCServer` for screen access, `_VZKeyEvent` and
`_VZScreenCoordinatePointerEvent` for input, `_setPerformanceMonitoringUnitEmulationEnabled` to boot Windows.
Private SPI can change or disappear in any macOS update, cannot ship on the Mac App
Store, and cannot be audited by customers who need to trust a tool that AI agents operate.

## Decision

OSMates uses only public, documented Apple APIs and open standards (virtio, UEFI, ACPI, cloud-init,
Windows unattended setup, MCP). It does not:

- look up classes or selectors that are absent from the SDK headers;
- depend on undocumented view hierarchies, layer contents or file formats;
- disable or work around SIP, AMFI, TCC or Gatekeeper;
- use restricted entitlements without Apple's approval;
- bypass guest operating system requirements (for example Windows `LabConfig` keys).

A technique that uses public API in a way Apple does not document (for example sending synthesized
`NSEvent`s to `VZVirtualMachineView`) is a grey area. It may be used only with an automated canary test and a
public fallback, and its use is recorded in an ADR.

## Consequences

Some features arrive later or work differently than they would with private SPI. Windows guests need an engine built
on Hypervisor.framework instead of Virtualization.framework. In return, macOS updates are less likely to break
the product, and "public APIs only" can be stated to customers truthfully.

## Amendments

- 2026-12-07: the rule binds OSMates' own code. DXMT, the third-party Direct3D 11 library the render server loads for
  Windows guests, keeps the Metal selectors its fork calls that the SDK's headers lack, named in
  [ADR-0087](0087-open-source-notices-and-sbom.md) point 5, which owns that exception.
