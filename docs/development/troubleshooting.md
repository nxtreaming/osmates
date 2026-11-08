# Troubleshoot a development build

Use this page when the CLI reaches an older daemon, a service is missing or a rebuilt app refuses launches.

Set `APP` to the build you want to run, for example:

```sh
APP=.build/xcode/Build/Products/Debug/OSMates.app
```

## The daemon runs another copy

Every copy of OSMates.app has the same bundle identifier, and `osmatesd` runs from whichever copy macOS chose for
the LaunchAgent. Running the app from Xcode puts a second copy in DerivedData, so the daemon can end up running that
copy's older code. `make integration` checks which copy the daemon runs from and switches to the one under test, at
the start and after every daemon restart a test makes.
When you try a build by hand, register it and restart the daemon first:

```sh
"$APP/Contents/MacOS/OSMates" --register-daemon
launchctl kickstart -k gui/$(id -u)/com.osmates.OSMates.Daemon
```

## A LaunchAgent service is missing

`--register-daemon` keeps the job definition launchd already has. After a change to a LaunchAgent's property list, such
as a new Mach service in osmatesd's, unregister first. Until then `osmatesd` logs the login or Remote service its job
lacks and serves the others:

```sh
"$APP/Contents/MacOS/OSMates" --unregister-daemon
"$APP/Contents/MacOS/OSMates" --register-daemon
```

## Builds do not match

A rebuilt app is another build of OSMates
([ADR-0093](../adr/0093-daemon-updates-restore-running-machines.md)): every process tells its
build by the signature of the `OSMates.app` it runs from, and the messages between processes of two builds are only the
bootstrap's, so the `osmates` of one checkout exits 75 against the `osmatesd` of another. An `osmatesd` whose app was
rebuilt under it restarts at the new build's first request when it runs nothing; while it runs machines or jobs it
refuses new launches until the new app finishes the update: run the app, or
`"$APP/Contents/MacOS/OSMates" --finish-update`. After the kickstart above, machines that ran keep their
workers of the earlier build: the new `osmatesd` lists them with that build and ends them only through `vm suspend`,
`vm stop` or a finish. Any change to the engine's sources changes its revision (`scripts/build/engine-revision.sh`, written
into the app's Info.plist by the last build phase), and the engine refuses memory another revision saved.

See also: [Development docs](index.md), [Building](building.md), [Guest tests](guest-tests.md).
