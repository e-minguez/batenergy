# batenergy (fork)

Fork of [batenergy](https://github.com/equaeghe/batenergy) by Erik Quaeghebeur.

Battery drain monitor for suspend/resume. Tracks how much battery was consumed during sleep and shows the stats via desktop notification after resuming.

## Changes from original

- **Desktop notification on resume** — sends a `notify-send` popup with drain stats after waking from sleep
- **Charging detection** — skips measurement when the battery is plugged in and charging (checks `BAT*/status`)
- **Bug fixes** — fixes array path expansion bugs (`BAT*`, `A*` globs now resolve correctly)
- **inotify-based notification** — uses systemd path units with kernel inotify, no polling or cron
- **Installation script** — `setup.sh` with `install`/`uninstall`/`status` commands
- **Improved output** — includes full duration breakdown, energy difference, and average drain rate
- **Robust readings** — median of several samples, ignores zero/garbage values, falls back to `capacity` %, waits for the gauge to settle after resume (some firmware, e.g. Apple SBS, serves stale or zero values)
- **Safe state handling** — baseline in `/run` (not world-writable `/tmp`), discarded when invalid or stale; drain rate only shown for sleeps ≥ 10 min
- **Diagnostics** — raw battery attributes logged to the journal (`journalctl -t systemd-sleep`)

## Features

- Tracks energy consumption during suspend (before/after comparison)
- Skips measurement when battery is charging (plugged in)
- Desktop notification with drain rate (mW, %/h) after resume
- Works with Wayland notification daemons (mako, dunst, swaync, etc.) via D-Bus
- Zero CPU overhead — inotify is event-driven

## Requirements

- Linux with `/sys/class/power_supply/BAT*`
- `notify-send` (for desktop notifications)
- systemd (for sleep hooks and user services)
- A notification daemon (mako, dunst, swaync, etc.)

## Installation

```bash
sudo bash setup.sh install
```

The installer copies the script as a root-owned file and sets `USER` to the user who ran `sudo`. Re-run it after changing `batenergy.sh` in this repo. Don't symlink the hook to a file in your home directory: root runs it.

## Uninstallation

```bash
sudo bash setup.sh uninstall
```

## Manual Setup

If you prefer not to use the setup script:

1. Copy the script to `/usr/local/bin/batenergy.sh` and make it executable.
2. Set `USER` to your username in the script.
3. Create a symlink in the systemd-sleep directory (systemd 262 only reads `/usr/lib/systemd/system-sleep`, not `/etc`):
   ```bash
   sudo ln -sf /usr/local/bin/batenergy.sh /usr/lib/systemd/system-sleep/batenergy.sh
   ```
4. Install and enable the user-level systemd units:
   ```bash
   cp batenergy-notify.{path,service} ~/.config/systemd/user/
   systemctl --user daemon-reload
   systemctl --user enable --now batenergy-notify.path
   ```

## How It Works

The script is invoked by `systemd-sleep` with two arguments:

| Stage | Arguments | What happens |
|-------|-----------|-------------|
| Before suspend | `pre suspend` | Saves timestamp + battery energy to `/run/batenergy.dat` |
| After resume | `post suspend` | Reads saved values, records resume time, starts `batenergy-report-*.service` via `systemd-run` and returns at once |
| Report (transient unit) | `report <type> <start> <energy> <resume>` | Waits for the gauge to settle, calculates drain, writes message to a file |

systemd-sleep keeps `user.slice` frozen until post hooks return, and kills processes they leave behind, so the slow reading runs in its own transient unit. Set `BATENERGY_INLINE=1` to run it inside the hook instead.

The user-level systemd `batenergy-notify.path` watches for the notification file and triggers `batenergy-notify.service` which sends the desktop notification via `notify-send` in the user's D-Bus session.

## Example Output

```
Slept 3h 0m (suspend).
Energy: 10437 → 9919 mWh (-518 mWh, -1.9 %).
Average rate: -172 mW (-0.65 %/h).
```

## Testing

```bash
# Simulate pre-suspend
sudo batenergy.sh pre suspend

# Simulate post-suspend (requires the pre data to exist)
sudo batenergy.sh post suspend

# Dry run as a normal user against a fake battery
BATENERGY_PS_DIR=/path/to/fake/power_supply BATENERGY_FILE=/tmp/x.dat \
  BATENERGY_NOTIFY_DIR=/tmp ./batenergy.sh pre suspend
```

## Files

| File | Purpose |
|------|---------|
| `batenergy.sh` | Main script (runs as root via systemd-sleep) |
| `batenergy-notify.path` | Watches for notification file via inotify (user systemd) |
| `batenergy-notify.service` | Sends desktop notification (user systemd) |
| `setup.sh` | Installation script |

## Credits

Original script by [Erik Quaeghebeur](https://github.com/equaeghe/batenergy).
Inspired by [Oliver Machacik's batdistrack](https://github.com/oliver-machacik/batdistrack).

## License

GPLv3 — same as the original [batenergy](https://github.com/equaeghe/batenergy).
