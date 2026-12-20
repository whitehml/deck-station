# dev/

Development-only Godot scripts: headless smoke and integration tests that
exercise the `RobotClient` contract.

This directory is excluded from the export via `exclude_filter="dev/*"` in
`export_presets.cfg`, so nothing here ships in the release bundle.

## Contents

- `dev_smoke.gd` — Headlessly drives the full client lifecycle, asserting each
  step across the GDExtension boundary that the Rust-side loopback test can't
  reach. Prints `SMOKE OK` and exits on success.
- `duo_smoke.gd` — Two-Deck play end to end: one `fake_rc`, a host instance
  and a guest instance. The guest is refused as busy, finds the host's beacon,
  mirrors its state, drives gamepad1, STOPs, is bumped off the host's slot,
  then takes over as host when the host quits. Prints `DUO host OK` and
  `DUO guest OK`.
- `usb_pad_smoke.gd` — the macOS XInput pad path (`UsbGamepads`), runnable on
  any OS: it plays the reports the bridge's `UsbPads` node would emit for an
  F310 on X, then checks the pad lists, claims GP1 with Start+A, drives
  `ui_accept`, reaches `fake_rc` as gamepad1, and releases on unplug. Needs a
  connected RC (`DECK_DS_MOCK=1` works). Prints `USBPAD OK`. Reading a real pad
  off USB is macOS-only and needs the hardware.

## Running

Stage the bridge, temporarily register the script as an autoload, then run
headless against the mock:

```sh
cd rust && cargo xtask stage
# add DevSmoke="*res://dev/dev_smoke.gd" to [autoload] in godot/project.godot
DECK_DS_MOCK=1 godot4 --headless --path godot
```

The autoload line is temporary — do not commit it.

For the Two-Deck test, register `DuoSmoke="*res://dev/duo_smoke.gd"` instead
and run three processes. Separate `XDG_DATA_HOME`s keep the two instances'
saved settings apart:

```sh
external/robocol/target/debug/fake_rc 20884 &
export DECK_DS_PEER=127.0.0.1 DECK_DS_PEER_PORT=20884 DECK_DS_BIND_PORT=0
XDG_DATA_HOME=/tmp/duo-h DUO_SMOKE=host godot4 --headless --path godot &
sleep 3
XDG_DATA_HOME=/tmp/duo-g DUO_SMOKE=guest godot4 --headless --path godot
```
