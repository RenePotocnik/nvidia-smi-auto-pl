# nvidia-smi-auto-pl

Automatic power limit controller for NVIDIA GPUs. It monitors GPU temperatures and adjusts `nvidia-smi -pl` (power limit) to keep GPUs within a configurable temperature range.

## How it works

- Polls GPU temperatures every `check_interval` seconds.
- When a GPU reaches `temp_limit`, its power limit is lowered in `step_watts` steps (multiplied by `step_critical_multiplier` when above `temp_limit_critical`). It never drops below `min_pl`.
- When a GPU cools below `temp_limit - temp_hysteresis`, the limit is raised back toward `default_pl`.
- `global_mode: true` applies the same limit to all GPUs; `global_mode: false` only limits the hot GPUs.
- On exit (SIGTERM/SIGINT), the original power limits are restored.

## Files

- `nvidia-pl-ctrl.sh` — the monitoring/control script. Records original limits at startup and restores them on shutdown.
- `config.yaml` — tuning parameters (thresholds, step sizes, intervals, GPU selection).
- `nvidia-pl-ctrl.service` — systemd unit to run the script as a root service; install the script and config at the paths in `ExecStart`.

## Requirements

- `nvidia-smi` in `PATH`; changing power limits requires root (or `CAP_SYS_ADMIN`).
- Run as a long-lived process: `nvidia-pl-ctrl.sh [config_path]` (defaults to `./config.yaml`).

## Example config

```yaml
default_pl: 350   # applied when all GPUs are cool
min_pl: 150       # absolute floor
temp_limit: 75    # start throttling at 75C
temp_limit_critical: 80  # double step size at/above 80C
check_interval: 5 # seconds between checks
gpu_ids: []       # empty = all GPUs
```
