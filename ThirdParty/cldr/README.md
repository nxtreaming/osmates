# Unicode CLDR

A new Windows machine's time zone is the Mac's IANA zone mapped to a Windows time zone ID, which the answer file's
`TimeZone` takes ([ADR-0115](../../docs/adr/0115-a-windows-iso-is-read-before-its-copy-and-installs-the-edition-region-keyboards-and-zone-chosen.md)).
CLDR keeps that mapping; ICU's own is not public on macOS.

- Taken from: `common/supplemental/windowsZones.xml` and `common/bcp47/timezone.xml` of the `release-49` tag
  (2026-10-21), at the commit `component.json`'s source names, unchanged.
- `scripts/cldr-windows-zones.swift` reads them and writes `OSMatesDomain/WindowsTimeZones.swift`, which is compiled
  into OSMates; the XML files are not shipped.
- License: Unicode-3.0, in `LICENSE`, the repository's own, unchanged.

To take a newer release, replace both files with the release's, update the commit, version and digests in
`component.json`, run `swift scripts/cldr-windows-zones.swift`, and check `WindowsTimeZonesTests`' counts.
