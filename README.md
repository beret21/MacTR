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
- **Disk I/O** with mirror bar chart (read/write history), per-drive rates when external disks are shown
- **External disks** — show any number of external drives alongside the internal disk: one as a gauge, two as a list, three or more taking turns every 5 seconds
- **USB hotplug** — auto-reconnect on plug/unplug and sleep/wake
- **Menu bar app** — runs in background, no dock icon
- **Connection status badge** — red indicator when LCD is disconnected
- **Software brightness** — 10 levels
- **Adaptive layout** — reads the CPU core layout at launch; up to 20 cores as per-core bars, more as a grid of boxes (tested up to the 36-core M5 Ultra)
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
./MacTR --cli --simulate 36 --ultra  # Show a simulated 36-core screen on the LCD
```

### Snapshot Mode

```bash
./MacTR --snapshot output.png            # Render one frame as PNG
./MacTR --snapshot output.png --cores 24 # Simulated 24-core screen (sample data)
./MacTR --snapshot output.png --cores 36 --ultra --external   # 36-core Ultra with one external disk
./MacTR --snapshot output.png --cores 10 --externals 2        # Two external disks (list layout)
```

## Dashboard

| Panel | Metrics |
|-------|---------|
| **CPU** | Usage % arc gauge, per-core bars (box grid above 20 cores), CPU temperature, load average (1/5/15 min) |
| **GPU** | Device/Renderer/Tiler utilization %, GPU memory, network traffic chart |
| **Memory** | Active/Wired/Compressed/Available breakdown, memory pressure, swap in/out chart |
| **Disk** | Internal disk usage plus the external drives you pick, read/write I/O chart with per-drive rates |
| **System** | Clock, date, uptime, process count, load average, battery, MacTR's own CPU/memory load |

### More screens

Two external disks — shown as a list with each drive's name, usage and free space:

![Two external disks](img/external-disks.png)

Mac Studio M5 Ultra (36-core CPU, 80-core GPU, 512 GB) — CPU cores as a grid of boxes, with one external disk:

![36-core M5 Ultra](img/ultra-36core.png)

Both screens are rendered from sample data with `--snapshot`.

## Supported Devices

| Device | VID:PID | Protocol | Status |
|--------|---------|----------|--------|
| Trofeo Vision 9.16 | `0416:5408` | LY Bulk | Tested |
| LY1 variant | `0416:5409` | LY1 Bulk | Supported (untested) |

## Acknowledgments

- [thermalright-trcc-linux](https://github.com/Lexonight1/thermalright-trcc-linux) — LY Bulk protocol reverse engineering
- [fermion-star/apple_sensors](https://github.com/fermion-star/apple_sensors) — IOHIDEventSystemClient temperature reading

## Changelog

### v1.3.25 (2026-12-31)
- CPU panels with more than 20 cores show each core as a small box (fill height and color for load, number inside) instead of a bar, with a smaller gauge to make room — fits up to the 36-core M5 Ultra
- Pick any number of external disks (Settings › Display › Disk, checkboxes in the order you pick them): one shows as a gauge, two as a list, three or more take turns every 5 seconds with page dots. Disk names are always shown
- The Ext I/O rate is the total of all selected external drives
- Fix the last core row being cut off at 16 cores
- The external disk chosen in 1.3.24 is kept

### v1.3.24 (2026-12-06)
- Fix a memory leak — MacTR grew to over 500 MB after two days. The metrics loop now drains its autorelease pool every pass, and log timestamps reuse one date formatter
- Remove the sustained-load watchlist (the "지속 부하" menu section, notifications, process scanning and the scan-intensity setting); its frequent events were what drove the leak

### v1.3.23 (2026-12-05)
- Per-drive I/O labels (Int / Ext) now stay in fixed positions; each value is right-aligned in its own slot instead of the whole line shifting as numbers change width

### v1.3.22 (2026-12-05)
- With an external disk selected, the Disk I/O chart shows per-drive read/write rates (internal and external) next to the combined totals
- Each volume is traced to its physical drive, so APFS external drives are split correctly

### v1.3.21 (2026-12-05)
- Optional external disk (Settings › Display › Disk) — the internal disk is always shown; pick one external drive to show it alongside
- With an external drive selected, the DISK panel shows both drives in two rows (gauge, total, used, free)
- An unplugged drive shows "Not connected" and updates as soon as it is plugged back in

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
