---
name: verify
description: Check a change to FleetMate or TicketsMate end to end before saying it works - both release builds, both editions of the app bundle, the Swift suite and the packaging tests. Use after any code change in this repo and before opening or updating a pull request.
---

# Verify a change in FleetMate and TicketsMate

One codebase builds two editions. A change is checked in both unless it is behind an edition check, and the report says which were built.

## Always

The command-line tool and the app.

```
swift build -c release --product fleetmate
```

```
swift build -c release --product FleetMateApp
```

The suite. Start with the tests for the code you changed, then run all of it before the pull request.

```
swift test --filter <SuiteName>
```

```
swift test
```

## When packaging, resources or the edition switch changed

Both app bundles.

```
make release-app
```

```
make release-app EDITION=ticketsmate
```

The packaging tests.

```
python3 -m unittest discover -s Tests/Packaging -v
```

## When the change is visual

Never check a visual change by opening the app on the machine a person is using: no test windows, no pointer or keyboard events, no screen capture. Render the view inside the test process to a PNG, on a build host, and read the picture. If the view has no render test yet, add one beside its other tests; that is part of the change.

## Report

Say which commands ran, how many tests passed, and what was not checked and why. A test that was skipped or timed out is reported as that, never as a pass.
