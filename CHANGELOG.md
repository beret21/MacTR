# Changelog

Full release history of MacTR, newest first. The README lists only the latest five releases.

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

### v1.3.17 (2026-11-21)
- Refresh interval now controls rendering only (default 1.0 s); the last frame is still sent every 0.5 s so the LCD never blanks
- Refresh interval is remembered across restarts
- LY protocol layer rewritten — handshake retries while the panel is not ready, bulk writes advance by bytes actually transferred
- Add LICENSE (MIT) and the third-party BSD notice for the temperature sensor code

### v1.3.16 (2026-08-02)
- Core layout (E/P clusters) detected at runtime from the IODeviceTree — correct on any Apple Silicon without code changes
- On-screen labels and alerts use the same hardware-reported source

### v1.3.15 (2026-08-02)
- Adaptive process scanning — idle every 60 s, 2 s as soon as a core saturates, then relaxes 2 → 5 → 15 → 60 s
- New setting (General › 감시 강도): power saving (120 s) / standard (adaptive, default) / precise (2 s)
- Opening the menu bar menu briefly tightens the scan

### v1.3.14 (2026-08-02)
- Fix "Update Error!" — repair the bundled Sparkle framework (two missing symlinks); the build script now refuses to package a broken framework
- Includes everything from 1.3.12–1.3.13: chronic CPU load detection, watchlist, alerts, history log

### v1.3.12 – v1.3.13 (2026-08-02) — withdrawn
- Withdrawn because these builds cannot auto-update; use v1.3.14 or later

### v1.3.11 (2026-07-17)
- Disk free space now includes purgeable space, matching Finder, instead of showing a nearly-full disk
- Disk capacity via Apple's volume API in decimal GB; the diskutil subprocess is removed

### v1.3.10 (2026-07-11)
- Memory arc color follows macOS memory pressure, not used %
- Disk capacity polled every ~30 s instead of every 2 s

### v1.3.9 (2026-07-11)
- Swap trend is an in/out mirror chart (out ↑ / in ↓), consistent with Network and Disk I/O; the center axis stays visible when idle

### v1.3.8 (2026-07-11)
- Swap shows three states: idle, active/heavy, and N/A (monitoring unavailable)

### v1.3.7 (2026-07-11)
- Add swap monitoring to the Memory panel (used size + in/out rate), colored by activity rather than size
- Move the Network chart to the GPU panel; GPU memory labeled "GPU Memory" (In Use / Allocated)

### v1.3.6 (2026-06-10)
- Fix display going blank — duplicate reconnects no longer close an active connection
- Fix race condition in metrics restart (thread-safe `startMetrics`)
- Logs via os_log, visible in Console.app

### v1.3.5 (2026-04-09)
- Fix metrics freeze after sleep/wake — CPU, GPU, Memory, Disk stayed frozen while clock kept updating
- Ensure metrics collection restarts on all reconnect paths (wake, hotplug, error recovery, manual reconnect)
- Add 5-second timeout to diskutil subprocess to prevent metrics queue from hanging
- Fix CLI mode not starting metrics collection (frames were never rendered)
- Add diagnostic logging for metrics lifecycle (start/stop/loop events)

### v1.3.4 (2026-04-05)
- Fix font cache bug — text rendered with wrong font weights across panels
- Fix snapshot mode (`--snapshot` without `--cores` produced no output)
- Stop metrics collection when LCD is disconnected (saves CPU/resources)

### v1.3.3 (2026-04-02)
- Fix app bundle permissions (700 → 755) for seamless Sparkle auto-updates

### v1.3.2 (2026-04-02)
- Clean inline release notes in update dialog (replaces GitHub page embed)

### v1.3.1 (2026-04-02)
- Show version number (MacTR vX.Y.Z) at top of menu bar dropdown
- Move "Check for Updates..." to dedicated section with ⌘U shortcut

### v1.3.0 (2026-04-02)
- Background metrics collection — frame refresh never blocked by system data
- Deadline-based frame timing for consistent 0.5s refresh intervals
- Auto-update via Sparkle (daily check + manual ⌘U)
- Disk metrics cached to reduce subprocess overhead

### v1.2.0 (2026-03-29)
- Add 180° rotation toggle in Settings > Display for displays with inverted orientation
- Rename temperature label from "Airflow" to "Temp"
- CLI: `--rotate` flag to enable 180° rotation

### v1.1.1 (2026-03-28)
- Fix: Disk I/O arithmetic overflow crash when disks are unmounted (e.g. DMG eject)

### v1.1.0 (2026-03-28)
- P-core / E-core distinction display
- Core type detection via `sysctl hw.perflevel0.logicalcpu`
- English day-of-week display
- Unified Network / I/O chart layout

### v1.0.0 (2026-03-28)
- 5-panel dashboard: CPU, GPU, Memory, Disk, System
- Airflow temperature (IOHIDEventSystemClient)
- Network traffic mirror bar chart (sysctl 64-bit)
- Disk I/O mirror bar chart (IOBlockStorageDriver)
- USB hotplug + sleep/wake recovery
- Menu bar app (NSStatusItem, connection status badge)
- Software brightness (10 levels)
- Adaptive layout for 8–24+ cores
- About menu with version display
- .app bundle packaging (embedded libusb)
