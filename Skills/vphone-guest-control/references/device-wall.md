# Multi-Machine Device Wall (`wall` commands)

Use `vphone-launchpad-cli wall ...` whenever a task targets more than one
virtual iPhone or manages the Device Wall (headless multi-VM orchestration,
memory budget guard, concurrency-limited cold boot queue, batch pause/resume,
group input, batch IPA install, or batch snapshot reversion).

## Target Selection

Every action command accepts one of:

- `--all` — all machines (`wall start` / `wall snapshot-revert`) or all running
  machines (input, `pause`, `rpc`, `screenshot`, `install-ipa`).
- `--targets a,b,c` — explicit comma-separated machine names.
- `--selected` — machines currently checked in Launchpad's Device Wall sync group.

Every command returns one JSON envelope on stdout:
`{ "command": "...", "total": N, "succeeded": S, "failed": F, "results": [ { "name", "libraryRoot", "ok", ... } ] }`.

## Lifecycle & Memory Guard

```bash
# Inspect host RAM budget, boot queue, and every machine's wall phase/FPS/transport
vphone-launchpad-cli wall status

# Start machines in headless Device Wall mode through the memory guard and boot queue
vphone-launchpad-cli wall start --targets phone1,phone2 --wait
vphone-launchpad-cli wall start --all --wait --force   # override RAM guard if explicitly requested

# Reclaim idle VirtIO balloon RAM then pause vCPUs (near-zero CPU)
vphone-launchpad-cli wall pause --all
vphone-launchpad-cli wall resume --all

# Stop machines and cancel any queued boots
vphone-launchpad-cli wall stop --all
```

## Multi-Machine Human-Like Input (Default)

All `wall` input commands route through each guest's `vphoned` `human_input`
engine (`input.tap`, `input.double_tap`, `input.long_press`, `input.swipe`,
`input.type`) with **`normalized: true` and `profile: "human"` by default**.
No seed is shared across machines, so every VM independently synthesizes its
own organic Bézier arc, landing dispersion, speed profile, micro-jitter, and
IMU coupling.

```bash
# Multi-machine swipe (0..1 normalized coords; auto-detects screen edge 1/2/4/8)
vphone-launchpad-cli wall swipe --all --from 0.5,0.8 --to 0.5,0.25 --stagger-ms 120
vphone-launchpad-cli wall swipe --all --from 0.5,0.8 --to 0.5,0.25 --profile flick
vphone-launchpad-cli wall swipe --all --from 0.5,0.98 --to 0.5,0.4 --edge 2   # unlock / Home

# Multi-machine tap, double-tap, long-press, and human-paced typing
vphone-launchpad-cli wall tap --all --x 0.5 --y 0.5 --stagger-ms 80
vphone-launchpad-cli wall double-tap --targets p1,p2 --x 0.5 --y 0.5 --interval 0.11
vphone-launchpad-cli wall long-press --all --x 0.5 --y 0.5 --seconds 1.2
vphone-launchpad-cli wall type "hello" --all --stagger-ms 150

# Hardware buttons, clipboard paste, and arbitrary vphoned RPC
vphone-launchpad-cli wall key home --all
vphone-launchpad-cli wall paste "exact text" --all
vphone-launchpad-cli wall rpc apps.launch '{"bundle_id":"com.apple.Preferences"}' --all

# Query or update persistent human-input defaults across all running machines
vphone-launchpad-cli wall human-profile --all
vphone-launchpad-cli wall human-profile --all --enabled true --jitter 0.8 --imu true --handedness right
```

Common tuning flags on `wall tap`, `wall double-tap`, `wall long-press`,
`wall swipe`, and `wall type`:

- `--profile human|linear` (plus `flick|drag` on `wall swipe`) — defaults to `human`.
- `--jitter <0..2>` — scales micro-jitter (`0` keeps smooth human curves with minimal jitter; default `1.0`).
- `--stagger-ms <0..10000>` — adds a random `0..N ms` per-device start offset.
- `--no-imu` / `--no-pace` — disables IMU coupling or inter-action pacing for that call.
- `--handedness right|left` and `--edge <0..15>` on `wall swipe`.

## Batch Operations

```bash
# Parallel screenshots into <out-dir>/<name>.png (or .jpg)
vphone-launchpad-cli wall screenshot --all --out-dir /tmp/wall-shots --format png

# Parallel IPA install (up to 3 concurrent; add --launch to open, --installd for ideviceinstaller)
vphone-launchpad-cli wall install-ipa /path/to/App.ipa --all --launch

# Parallel snapshot revert (stop -> revert with APFS concurrency limit -> optional wall restart)
vphone-launchpad-cli wall snapshot-revert --all --name clean --restart
vphone-launchpad-cli wall snapshot-revert --all --latest --restart
```
