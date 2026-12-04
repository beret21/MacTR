# MacTR

[한국어](README.ko.md)

**Mac + Thermalright** — Native macOS menu bar app for the Thermalright Trofeo Vision 9.16 LCD display.

Turns the 1920x480 LCD on your Thermalright CPU cooler into a real-time system monitoring dashboard, directly from macOS. No Windows required.

![System Monitor Dashboard](img/monitor-final.png)

## Features

- **5-panel dashboard**: CPU, GPU, Memory, Disk, System
- **CPU temperature** via IOHIDEventSystemClient (no sudo required)
- **180° rotation toggle** — Settings option for displays with inverted orientation
- **Network traffic** with mirror bar chart (download/upload history)
- **Disk I/O** with mirror bar chart (read/write history)
- **Optional external disk** — show an external drive alongside the internal disk
- **USB hotplug** — auto-reconnect on plug/unplug and sleep/wake
- **Menu bar app** — runs in background, no dock icon
- **Connection status badge** — red indicator when LCD is disconnected
- **Software brightness** — 10 levels
- **Adaptive layout** — supports 8 to 24+ CPU cores (M1 through M5)
- **Auto-update** — daily check via Sparkle, or manual ⌘U

## Hardware

| | |
|---|---|
| **Product** | <a href="https://www.thermalright.com/product/trofeo-vision-9-16-lcd-black/" target="_blank">Thermalright Trofeo Vision 9.16 LCD</a> (<a href="https://www.thermalright.com/product/trofeo-vision-9-16-lcd-white/" target="_blank">White</a>) |
| **Display** | 9.16" IPS, 1920 x 480 |
| **Connection** | USB Type-C (USB 2.0) |
| **Windows Software** | [TRCC (official)](https://www.thermalright.com/support/download/) |

## Requirements

- macOS 26 (Tahoe) — developed and tested
- macOS 15 (Sequoia) — likely compatible (not tested)
- macOS 14 (Sonoma) — may work with minor changes (not tested)
- Apple Silicon (M1/M2/M3/M4/M5)
- [Homebrew](https://brew.sh)
- Thermalright LCD cooler (Trofeo Vision 9.16 or compatible)
- USB-C direct connection

## Install

### Download (recommended)

1. Download `MacTR-x.y.z.zip` from [Releases](https://github.com/beret21/MacTR/releases)
2. Unzip and move `MacTR.app` to Applications
3. After initial install, updates are delivered automatically via Sparkle

### Build from source

```bash
brew install libusb pkg-config

git clone https://github.com/beret21/MacTR.git
cd MacTR
swift build -c release

.build/release/MacTR
```

## Usage

### GUI Mode (default)

```bash
./MacTR
```

Runs as a menu bar app. Click the display icon to see connection status, open Settings, or quit.

### CLI Mode

```bash
./MacTR --cli                    # System monitor on LCD
./MacTR --cli --rotate           # Enable 180° rotation
./MacTR --cli --test             # USB connection test
./MacTR --cli -b 7              # Set brightness level 7
```

### Snapshot Mode

```bash
./MacTR --snapshot output.png            # Render one frame as PNG
./MacTR --snapshot output.png --cores 24 # Simulate 24-core layout
```

## Dashboard

| Panel | Metrics |
|-------|---------|
| **CPU** | Usage % arc gauge, per-core bars, CPU temperature, load average (1/5/15 min) |
| **GPU** | Device/Renderer/Tiler utilization %, GPU memory, network traffic chart |
| **Memory** | Active/Wired/Compressed/Available breakdown, memory pressure, swap in/out chart |
| **Disk** | Internal disk usage (optional external drive), read/write I/O chart |
| **System** | Clock, date, uptime, process count, load average, battery, MacTR's own CPU/memory load |

## Supported Devices

| Device | VID:PID | Protocol | Status |
|--------|---------|----------|--------|
| Trofeo Vision 9.16 | `0416:5408` | LY Bulk | Tested |
| LY1 variant | `0416:5409` | LY1 Bulk | Supported (untested) |

## Acknowledgments

- [thermalright-trcc-linux](https://github.com/Lexonight1/thermalright-trcc-linux) — LY Bulk protocol reverse engineering
- [fermion-star/apple_sensors](https://github.com/fermion-star/apple_sensors) — IOHIDEventSystemClient temperature reading

## Changelog

### v1.3.22 (2026-12-05)
- With an external disk selected, the Disk I/O chart shows per-drive read/write rates (internal and external) next to the combined totals
- Each volume is traced to its physical drive, so APFS external drives are split correctly

### v1.3.21 (2026-12-05)
- Optional external disk (Settings › Display › Disk) — the internal disk is always shown; pick one external drive to show it alongside
- With an external drive selected, the DISK panel shows both drives in two rows (gauge, total, used, free)
- An unplugged drive shows "Not connected" and updates as soon as it is plugged back in

### v1.3.20 (2026-11-21)
- Fix the MEMORY breakdown where "Compressed" overlapped its value at 10 GB or more — values are right-aligned, labels shrink only when they would collide
- Values of 100 GB or more are shown without a decimal (e.g. 128G)

### v1.3.19 (2026-11-21)
- MacTR itself uses about half the CPU (measured 7.3% → 3.5% of one core)
- Menu bar icon is redrawn only when the connection state changes; background drawn once and reused; frames drawn directly in panel orientation
- Disk free space checked every minute, temperature every 5 seconds
- SYSTEM panel bottom block titled "MacTR Process Load" — CPU as % of one core and % of total system load

### v1.3.18 (2026-11-21)
- Show MacTR's own CPU use, its share of all CPU work, and its memory footprint at the bottom of the SYSTEM panel
- Uptime shown as days, hours and minutes (e.g. 16d 15h 38m)
- Fix the SYSTEM panel divider drawn across the Processes row; values right-aligned

Older releases: see [CHANGELOG.md](CHANGELOG.md) for the full release history.

## Support

If you find this useful, consider buying me a coffee :)

[![ko-fi](https://ko-fi.com/img/githubbutton_sm.svg)](https://ko-fi.com/beret21)

## Contact

Questions, bugs, or feature requests? [Open an issue](https://github.com/beret21/MacTR/issues).

## License

MIT. See [LICENSE](LICENSE).

The LY protocol was implemented independently, based on the protocol reverse-engineered by [thermalright-trcc-linux](https://github.com/Lexonight1/thermalright-trcc-linux) (GPL-3.0). No code from that project is included here. The project is credited out of courtesy.

---

Built with Swift 6.3 + libusb. Co-developed with [Claude](https://claude.ai).
