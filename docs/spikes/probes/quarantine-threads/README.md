# Probe: quarantine properties written on several threads

What the FX-161 note of
[ADR-0129](../../../adr/0129-files-a-guest-hands-the-mac-arrive-quarantined-as-downloads-do.md) rests on, and Apple
does not document: whether LaunchServices keeps every quarantine one process writes through
`URLResourceValues.quarantineProperties` on several threads at once. It is evidence, not product code, and is kept as
it was run.

`quarantine-threads.swift` makes `<threads>` times `<per thread>` files in `<folder>`, writes on each the properties
`GuestFileQuarantine` writes and reads them back at once on the same thread, then reads the incomplete ones again
0.1, 0.5, 2 and 5 s later. `none` takes no lock, `write` one lock around each write, `all` around each read too. It
prints the writes, the failed writes and the files read back without agent, bundle identifier or type, then deletes
the folder.

`lost-events.swift` writes and reads back the same way without a lock, keeps the files and names the incomplete ones;
`read` reads them again in a new process.

```sh
swiftc -O -o .build/quarantine-threads docs/spikes/probes/quarantine-threads/quarantine-threads.swift
.build/quarantine-threads <folder> <threads> <per thread> none|write|all
swiftc -O -o .build/lost-events docs/spikes/probes/quarantine-threads/lost-events.swift
.build/lost-events write <folder> <threads> <per thread>
.build/lost-events read <path>...
xattr -p com.apple.quarantine <path>
sqlite3 -readonly ~/Library/Preferences/com.apple.LaunchServices.QuarantineEventsV2 \
  "select count(*) from LSQuarantineEvent where LSQuarantineEventIdentifier = '<identifier>'"
```

Every run adds a row to the account's quarantine events database for each write it keeps.

On macOS 27.0.1 (26A434):

| Date | Runs | Read back incomplete |
|---|---|---|
| 2026-11-07 | `none`, 320 writes, four runs | 11, 142, 10 and 8, the same 5 s later |
| 2026-11-07 | four processes at once, each with its writes serialized, 320 writes each | 0 each |
| 2026-11-08 | `none`, 23 runs of 320 to 2,400 writes on 4 to 128 threads, 7 of them beside 12 busy loops | 37 of 27,444 |
| 2026-11-08 | `write`, 7 runs of 320 to 2,400 writes on 8 to 48 threads | 0 of 12,640 |
| 2026-11-08 | `lost-events`, 2,400 writes on 24 threads | 4, each with the attribute `0081;<time>;;<identifier>`, no row with that identifier, and the same three properties in a new process |

An incomplete read-back has `LSQuarantineEventIdentifier`, `LSQuarantineIsOwnedByCurrentUser` and
`LSQuarantineTimeStamp` alone. 2,400 writes on 12 threads took 7.7 s without a lock and 4.3 s with one.
