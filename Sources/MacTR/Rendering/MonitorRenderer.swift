// MonitorRenderer.swift — System Monitor 5-panel dashboard
//
// Set 1: CPU | GPU | Memory | Disk | System
// Ported from trcc_monitor.py render_* functions.

import AppKit
import CoreGraphics
import Foundation

final class MonitorRenderer: FrameRenderer, @unchecked Sendable {

    private let collector = SystemMetricsCollector()

    // Background metrics collection — decoupled from frame loop for consistent refresh
    private let metricsQueue = DispatchQueue(label: "com.thermalvision.metrics")
    private var metricsRunning = false
    private let lock = NSLock()

    // Cached snapshots (written by metricsQueue, read by render thread)
    private var _cpu: CPUSnapshot?
    private var _mem: MemorySnapshot?
    private var _gpu: GPUSnapshot?
    private var _disk: DiskSnapshot?
    private var _net: NetworkSnapshot?
    private var _diskIO: DiskIOSnapshot?
    private var _temp: TemperatureSnapshot?
    private var _bat: BatterySnapshot?
    private var _sys: SystemSnapshot?
    /// Set when a volume is mounted/unmounted, so the DISK panel updates without
    /// waiting for the 60 s free-space cycle.
    private var _diskDirty = false
    private var volumeObservers: [NSObjectProtocol] = []

    // Reusable CGContext — avoids allocating 3.6MB every 0.5s (prevents CG raster data leak)
    private var reusableCtx: CGContext?
    /// Pre-rendered background pixels per orientation. The full-frame gradient was
    /// recomputed every frame (~7 ms); a memcpy of the cached pixels costs ~0.3 ms.
    private var bgCache: [Bool: CGImage] = [:]

    // Ring buffers for sparklines (last 60 samples = 30 seconds)
    private let sparklineSize = 60
    private var netRxHistory: [Double] = []
    private var netTxHistory: [Double] = []
    private var diskReadHistory: [Double] = []
    private var diskWriteHistory: [Double] = []
    private var swapInHistory: [Double] = []
    private var swapOutHistory: [Double] = []

    private func pushSample(_ buffer: inout [Double], _ value: Double) {
        buffer.append(value)
        if buffer.count > sparklineSize { buffer.removeFirst() }
    }

    /// Start background metrics collection. Call before first render().
    /// Primes all metrics synchronously, then starts async collection loop.
    /// Safe to call multiple times — returns immediately if already running.
    func startMetrics() {
        lock.lock()
        guard !metricsRunning else { lock.unlock(); return }
        metricsRunning = true
        lock.unlock()
        log("[Metrics] Starting collection...")
        // Open the log and reclaim old sessions once, at startup (§4.5 rule 5) —
        // the steady-state loop must never walk the filesystem.
        MetricsLogger.shared.start()
        LogRetention.runStartupMaintenance()
        // First pass: prime CPU ticks (deltas will be zero)
        let cpu0 = collector.collectCPU()
        let mem = collector.collectMemory()
        let bat = collector.collectBattery()
        let sys = collector.collectSystem()
        let gpu = collector.collectGPU()
        let disk = collector.collectDisk()
        let net = collector.collectNetwork()
        let diskIO = collector.collectDiskIO()
        let temp = collector.collectTemperature()
        lock.lock()
        _cpu = cpu0; _mem = mem; _bat = bat; _sys = sys
        _gpu = gpu; _disk = disk; _net = net; _diskIO = diskIO; _temp = temp
        lock.unlock()

        // Second pass: get real CPU deltas
        Thread.sleep(forTimeInterval: 0.3)
        let cpu1 = collector.collectCPU()
        lock.lock()
        _cpu = cpu1
        lock.unlock()

        // Re-read the DISK panel as soon as a drive is plugged in or ejected.
        if volumeObservers.isEmpty {
            let nc = NSWorkspace.shared.notificationCenter
            for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
                volumeObservers.append(nc.addObserver(forName: name, object: nil, queue: nil) {
                    [weak self] _ in
                    guard let self else { return }
                    self.lock.lock(); self._diskDirty = true; self.lock.unlock()
                })
            }
        }

        // Start async collection loop
        metricsQueue.async { [weak self] in self?.metricsLoop() }
    }

    func stopMetrics() {
        log("[Metrics] Stopping collection")
        metricsRunning = false
    }

    private func metricsLoop() {
        log("[Metrics] Loop started on metricsQueue")
        var slowTick = 0
        var tempTick = 10    // first pass collects immediately
        var diskTick = 120
        var diskSelection = DiskSelection.selectedUUID
        var diagTick = 600   // scan immediately on first pass — existing filings are evidence
        while metricsRunning {
            // Fast metrics every tick
            let cpu = collector.collectCPU()
            let mem = collector.collectMemory()
            let bat = collector.collectBattery()
            let sys = collector.collectSystem()
            lock.lock()
            _cpu = cpu; _mem = mem; _bat = bat; _sys = sys
            lock.unlock()

            // §4.4/§4.6 — history and watchlist run on the metrics queue, never on the
            // 0.5s USB render path. Both are counter/state updates plus an append.
            MetricsLogger.shared.record(cpu: cpu, mem: mem, temp: _temp)
            Watchlist.shared.observe(cpu: cpu)

            // Slow metrics every 4th tick (~2s). net/diskIO are rates → need a steady interval.
            slowTick += 1
            if slowTick >= 4 {
                let gpu = collector.collectGPU()
                let net = collector.collectNetwork()
                let diskIO = collector.collectDiskIO()
                lock.lock()
                _gpu = gpu; _net = net; _diskIO = diskIO
                lock.unlock()
                slowTick = 0
            }

            // Temperature every ~5 s: each read is an IPC round trip per sensor into
            // the HID event system, and airflow temperature moves slowly.
            tempTick += 1
            if tempTick >= 10 {
                let temp = collector.collectTemperature()
                lock.lock(); _temp = temp; lock.unlock()
                tempTick = 0
            }

            // Free space every ~60 s: the important-usage capacity query goes through
            // the CacheDelete daemon (and logs there) on every call, and free space
            // changes slowly.
            // …but immediately when the user picks another volume or a drive comes/goes.
            diskTick += 1
            let selection = DiskSelection.selectedUUID
            lock.lock(); let mountChanged = _diskDirty; _diskDirty = false; lock.unlock()
            if selection != diskSelection || mountChanged {
                diskSelection = selection
                diskTick = 120
            }
            if diskTick >= 120 {
                let disk = collector.collectDisk()
                lock.lock(); _disk = disk; lock.unlock()
                diskTick = 0
            }

            // The full process walk is the only expensive periodic operation here
            // (~7ms for ~850 processes), so it is paced rather than run flat out.
            // The gate itself is free: saturation comes from the per-core sample above.
            if ScanScheduler.shared.shouldScan(saturated: cpu.saturatedCount > 0) {
                Watchlist.shared.observeProcesses()
            }

            // macOS' own CPU-limit filings — cheap directory listing, checked every
            // ~5 min. This is pre-adjudicated evidence, so it needs no thresholds.
            diagTick += 1
            if diagTick >= 600 {
                Watchlist.shared.scanDiagnosticReports()
                diagTick = 0
            }

            Thread.sleep(forTimeInterval: 0.5)
        }
        log("[Metrics] Loop exited (metricsRunning=false)")
    }

    /// Render with fully simulated data (for screenshots — no real system info)
    func renderSimulated(coreCount: Int) -> CGImage? {
        let fakeCores = (0..<coreCount).map { _ in Double.random(in: 5...95) }
        let simPCount = max(coreCount - 2, coreCount * 3 / 4)
        let simECount = max(coreCount - simPCount, 0)
        let simESlice = fakeCores.prefix(simECount)
        let simPSlice = fakeCores.dropFirst(simECount)
        let cpu = CPUSnapshot(perCore: fakeCores,
                              total: fakeCores.reduce(0, +) / Double(coreCount),
                              loadAvg: (3.5, 4.2, 3.8),
                              pCoreCount: simPCount,
                              maxCore: fakeCores.max() ?? 0,
                              saturatedCount: fakeCores.filter { $0 >= CPUThresholds.saturated }.count,
                              pCoreAvg: simPSlice.isEmpty ? 0 : simPSlice.reduce(0, +) / Double(simPSlice.count),
                              eCoreAvg: simESlice.isEmpty ? 0 : simESlice.reduce(0, +) / Double(simESlice.count),
                              coreHighLoadSince: [:])
        let gb: UInt64 = 1024 * 1024 * 1024
        let mem = MemorySnapshot(
            total: 32 * gb, active: 8 * gb, wired: 4 * gb,
            compressed: 2 * gb, available: 18 * gb,
            swapUsed: 512 * 1024 * 1024, swapTotal: 4 * gb,
            swapInPerSec: 5_000_000, swapOutPerSec: 12_000_000,  // → red, visible snapshot
            swapAvailable: true, pressure: 1)
        let bat = BatterySnapshot(percent: 85, isCharging: false, isPresent: true)
        let sys = SystemSnapshot(uptimeSeconds: 86400 + 7200 + 1800, processCount: 412,
                                 selfCPUPercent: 1.8, selfShareOfLoad: 4,
                                 selfFootprintBytes: 92 * 1_048_576)
        var disk = DiskSnapshot(totalGB: 1000, usedGB: 420, freeGB: 580, name: "Macintosh HD")
        if ProcessInfo.processInfo.arguments.contains("--external") {
            disk.external = ExternalDisk(name: "Extender", mounted: true,
                                         totalGB: 500, usedGB: 110, freeGB: 390)
        }
        let simSplit = disk.external == nil ? nil
            : DiskIOSplit(internalRead: 12_400_000, internalWrite: 7_100_000,
                          externalRead: 2_600_000, externalWrite: 900_000)
        let net = NetworkSnapshot(rxBytesPerSec: 2_500_000, txBytesPerSec: 350_000)
        let diskIO = DiskIOSnapshot(readBytesPerSec: 15_000_000, writeBytesPerSec: 8_000_000,
                                    perDrive: simSplit)
        let temp = TemperatureSnapshot(cpuTemp: 52, gpuTemp: 45, thermalState: 0)
        let gpu = GPUSnapshot(name: "Apple GPU", cores: 30,
                              deviceUtil: 12, rendererUtil: 8, tilerUtil: 5,
                              memUsedMB: 1280, memAllocMB: 2560)

        // Fill sparklines with random history
        for _ in 0..<sparklineSize {
            pushSample(&netRxHistory, Double.random(in: 500_000...5_000_000))
            pushSample(&netTxHistory, Double.random(in: 100_000...800_000))
            pushSample(&diskReadHistory, Double.random(in: 1_000_000...30_000_000))
            pushSample(&diskWriteHistory, Double.random(in: 500_000...15_000_000))
            pushSample(&swapInHistory, Double.random(in: 1_000_000...20_000_000))
            pushSample(&swapOutHistory, Double.random(in: 2_000_000...40_000_000))
        }

        let w = Layout.width, h = Layout.height
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(h)); ctx.scaleBy(x: 1, y: -1)
        Draw.gradientBackground(ctx)
        renderCPU(ctx, cpu: cpu, temp: temp)
        renderGPU(ctx, gpu: gpu, temp: temp, net: net)
        renderMemory(ctx, mem: mem)
        renderDisk(ctx, disk: disk, diskIO: diskIO)
        renderSystem(ctx, bat: bat, sys: sys)
        return ctx.makeImage()
    }

    private func background(rotate180: Bool, w: Int, h: Int) -> CGImage {
        if let cached = bgCache[rotate180] { return cached }
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                            bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        if rotate180 {
            ctx.translateBy(x: CGFloat(w), y: CGFloat(h))
            ctx.scaleBy(x: -1, y: -1)
        }
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        Draw.gradientBackground(ctx)
        let image = ctx.makeImage()!
        bgCache[rotate180] = image
        return image
    }

    /// - Parameter rotate180: draw the frame turned 180° (device orientation), so the
    ///   encoder does not need a second full-frame pass to rotate it.
    func render(rotate180: Bool = false) -> CGImage? {
        // Read cached metrics (never blocks — uses latest available values)
        lock.lock()
        guard let cpu = _cpu, let mem = _mem, let gpu = _gpu,
              let disk = _disk, let net = _net, let diskIO = _diskIO,
              let temp = _temp, let bat = _bat, let sys = _sys
        else {
            lock.unlock()
            return nil
        }
        lock.unlock()

        // Update sparkline histories
        pushSample(&netRxHistory, net.rxBytesPerSec)
        pushSample(&netTxHistory, net.txBytesPerSec)
        pushSample(&diskReadHistory, diskIO.readBytesPerSec)
        pushSample(&diskWriteHistory, diskIO.writeBytesPerSec)
        pushSample(&swapInHistory, mem.swapInPerSec)
        pushSample(&swapOutHistory, mem.swapOutPerSec)

        // Reuse CGContext to prevent CG raster data memory growth
        let w = Layout.width
        let h = Layout.height
        if reusableCtx == nil {
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            reusableCtx = CGContext(
                data: nil, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        }
        guard let ctx = reusableCtx else { return nil }

        // Background: an identity-transform .copy blit of cached pixels replaces the
        // per-frame gradient. It is drawn before any transform so CG takes the plain
        // copy path; the cached image already carries the orientation.
        ctx.saveGState()
        ctx.setBlendMode(.copy)
        ctx.draw(background(rotate180: rotate180, w: w, h: h),
                 in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.restoreGState()

        ctx.saveGState()
        if rotate180 {
            ctx.translateBy(x: CGFloat(w), y: CGFloat(h))
            ctx.scaleBy(x: -1, y: -1)
        }
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)

        // Panels
        renderCPU(ctx, cpu: cpu, temp: temp)
        renderGPU(ctx, gpu: gpu, temp: temp, net: net)
        renderMemory(ctx, mem: mem)
        renderDisk(ctx, disk: disk, diskIO: diskIO)
        renderSystem(ctx, bat: bat, sys: sys)

        let image = ctx.makeImage()
        ctx.restoreGState()
        return image
    }

    // MARK: - CPU Panel

    private func renderCPU(_ ctx: CGContext, cpu: CPUSnapshot, temp: TemperatureSnapshot) {
        let x = Layout.panelX(0)
        let pw = Layout.panelWidth
        let py = Layout.panelY
        let ph = Layout.panelHeight

        Draw.panel(ctx, x: x, y: py, w: pw, h: ph, accent: Color.blue)
        Draw.text(ctx, "CPU", x: x + 20, y: py + 14, font: Fonts.system(24, weight: .bold), color: Color.blue)
        // Arc gauge
        let gcx = x + 100, gcy = py + 138
        // Arc length = mean (utilization gauge), COLOR = distribution-based severity.
        // The mean alone cannot express saturation: 2 of 10 cores pegged moves it by
        // at most 20pp, so a mean-colored arc stays green through a chronic stall (§2-B).
        let cpuSev = cpu.severity()
        Draw.arcGauge(ctx, cx: gcx, cy: gcy, radius: 70,
                      percent: cpu.total,
                      color: Color.forSeverity(cpuSev),
                      colorDark: Color.forSeverityDark(cpuSev), thickness: 13)
        Draw.centeredText(ctx, String(format: "%.0f", cpu.total),
                          cx: gcx, y: gcy - 28,
                          font: Fonts.system(50, weight: .bold), color: Color.textW)
        Draw.centeredText(ctx, "%", cx: gcx, y: gcy + 24,
                          font: Fonts.system(20), color: Color.textS)

        // Per-core bars — E-cores first, then P-cores, shifted down half a row
        let barX = x + 194
        let barW = pw - 218
        let coreCount = cpu.perCore.count
        let bottomLimit = py + ph - 96
        let fontSize: CGFloat = coreCount > 16 ? 12 : (coreCount > 10 ? 14 : 16)
        let barH = coreCount > 16 ? 8 : (coreCount > 10 ? 10 : 10)
        let spacing = min(36, (bottomLimit - py - 18) / max(coreCount, 1))
        let startY = py + 18 + spacing / 2  // shifted down half a row

        let pCoreCount = cpu.pCoreCount
        let eCoreCount = coreCount - pCoreCount

        // Which array index is which core comes from CoreTopology, which reads
        // cluster-type out of the IODeviceTree. Nothing here assumes a layout, so
        // this renders correctly on any Apple Silicon part regardless of how its
        // clusters are ordered. Display order (E rows first) stays a presentation
        // choice and is kept separate from where the cores actually live.
        let rows = CoreTopology.displayRows()
        for (row, entry) in rows.enumerated() {
            let by = startY + row * spacing
            if by + Int(fontSize) > bottomLimit { break }

            let coreIndex = entry.index
            let isECore = entry.isEfficiency
            let label = entry.label

            let pct = coreIndex < cpu.perCore.count ? cpu.perCore[coreIndex] : 0

            // Severity color applies to EVERY core, E-cores included. Excluding E-cores
            // from the color scale hid this exact failure: two E-cores sat at 80%+ for
            // 8 days showing a calm cyan bar (§2-A). E-cores are identified by the
            // label, not by opting them out of the alert scale.
            let barColor = Color.forPercent(pct)

            Draw.text(ctx, label, x: barX, y: by,
                      font: Fonts.system(fontSize), color: isECore ? Color.cyan : Color.textD)
            Draw.bar(ctx, x: barX + 28, y: by + 4, w: barW - 104, h: barH,
                     percent: pct, color: barColor)
            Draw.text(ctx, String(format: "%.0f%%", pct),
                      x: barX + barW - 72, y: by,
                      font: Fonts.system(fontSize), color: Color.textS)

            // §4.3 — how long this core has been saturated. "82%" alone reads the same
            // at 8 seconds and 8 days; the duration is what separates a benign spike
            // from chronic load, and it is what the user needed in order not to wait.
            if let dur = cpu.highLoadDuration(coreIndex) {
                let chronic = dur >= CPUThresholds.chronic
                Draw.text(ctx, Draw.formatDurationShort(dur),
                          x: barX + barW - 30, y: by,
                          font: Fonts.system(fontSize - 1, weight: chronic ? .bold : .regular),
                          color: chronic ? Color.red : Color.orange)
            }
        }

        // Airflow temperature + Load average at panel bottom
        let bottomY = py + ph - 92
        if let cpuTemp = temp.cpuTemp {
            let tempColor = cpuTemp > 65 ? Color.red : (cpuTemp > 50 ? Color.orange : Color.green)
            Draw.text(ctx, "Temp", x: x + 16, y: bottomY,
                      font: Fonts.system(22, weight: .medium), color: Color.textL)
            Draw.text(ctx, String(format: "%.0f°C", cpuTemp),
                      x: x + 76, y: bottomY - 2,
                      font: Fonts.system(30, weight: .bold), color: tempColor)
        }

        let (l1, l5, l15) = cpu.loadAvg
        Draw.text(ctx, String(format: "Load  %.1f / %.1f / %.1f", l1, l5, l15),
                  x: x + 16, y: bottomY + 38,
                  font: Fonts.system(18), color: Color.textD)
    }

    // MARK: - GPU Panel

    private func renderGPU(_ ctx: CGContext, gpu: GPUSnapshot, temp: TemperatureSnapshot,
                           net: NetworkSnapshot) {
        let x = Layout.panelX(1)
        let pw = Layout.panelWidth
        let py = Layout.panelY

        Draw.panel(ctx, x: x, y: py, w: pw, h: Layout.panelHeight, accent: Color.magenta)
        Draw.text(ctx, "GPU", x: x + 20, y: py + 14,
                  font: Fonts.system(24, weight: .bold), color: Color.magenta)
        if gpu.cores > 0 {
            Draw.text(ctx, "\(gpu.cores) cores", x: x + pw - 95, y: py + 16,
                      font: Fonts.system(18), color: Color.textD)
        }

        // Arc gauge
        let gcx = x + 100, gcy = py + 138
        Draw.arcGauge(ctx, cx: gcx, cy: gcy, radius: 70,
                      percent: Double(gpu.deviceUtil),
                      color: Color.magenta, colorDark: Color.magentaD, thickness: 13)
        Draw.centeredText(ctx, "\(gpu.deviceUtil)", cx: gcx, y: gcy - 28,
                          font: Fonts.system(50, weight: .bold), color: Color.textW)
        Draw.centeredText(ctx, "%", cx: gcx, y: gcy + 24,
                          font: Fonts.system(20), color: Color.textS)

        // Utilization bars
        let rx = x + 194
        let rw = pw - 218
        var ry = py + 48

        Draw.text(ctx, "Utilization", x: rx, y: ry,
                  font: Fonts.system(18), color: Color.textL)
        ry += 28

        let items: [(String, Int, CGColor)] = [
            ("Device", gpu.deviceUtil, Color.magenta),
            ("Renderer", gpu.rendererUtil, Color.purple),
            ("Tiler", gpu.tilerUtil, Color.cyan),
        ]
        for (label, val, color) in items {
            Draw.text(ctx, label, x: rx, y: ry,
                      font: Fonts.system(19), color: Color.textL)
            Draw.text(ctx, "\(val)%", x: rx + rw - 46, y: ry,
                      font: Fonts.system(19), color: Color.textS)
            Draw.bar(ctx, x: rx, y: ry + 24, w: rw, h: 10,
                     percent: Double(val), color: color)
            ry += 48
        }

        // GPU Memory — full-width single line: "GPU Memory   {used} / {alloc} MB"
        // (unified memory share used by the GPU; In Use bold-white, Allocated dim)
        let gmX = x + 16
        let gmW = pw - 32
        let gmY = py + 244
        Draw.text(ctx, "GPU Memory", x: gmX, y: gmY,
                  font: Fonts.system(20), color: Color.textL)
        let usedFont = Fonts.system(19, weight: .semibold)
        let allocFont = Fonts.system(19)
        let usedPart = "\(gpu.memUsedMB)"
        let allocPart = " / \(gpu.memAllocMB) MB"
        let usedW = (usedPart as NSString).size(withAttributes: [.font: usedFont]).width
        let allocW = (allocPart as NSString).size(withAttributes: [.font: allocFont]).width
        let rightEdge = CGFloat(gmX + gmW)
        Draw.text(ctx, usedPart, x: Int(rightEdge - allocW - usedW), y: gmY,
                  font: usedFont, color: Color.textW)
        Draw.text(ctx, allocPart, x: Int(rightEdge - allocW), y: gmY,
                  font: allocFont, color: Color.textD)
        if gpu.memAllocMB > 0 {
            Draw.bar(ctx, x: gmX, y: gmY + 30, w: gmW, h: 11,
                     percent: Double(gpu.memUsedMB) / Double(gpu.memAllocMB) * 100,
                     color: Color.magenta)
        }

        // Network mirror bar chart — bottom (moved here from the Memory panel)
        let netDividerY = py + Layout.panelHeight - 120
        let netChartY = netDividerY + 22
        let netChartH = py + Layout.panelHeight - netChartY - 6
        Draw.line(ctx, from: CGPoint(x: x + 16, y: netDividerY),
                  to: CGPoint(x: x + pw - 16, y: netDividerY), color: Color.border)
        Draw.text(ctx, "Network", x: x + 16, y: netDividerY + 4,
                  font: Fonts.system(17, weight: .medium), color: Color.textL)
        Draw.mirrorBarChart(ctx,
            topValues: netRxHistory, bottomValues: netTxHistory,
            x: x + 16, y: netChartY, w: pw - 32, h: netChartH,
            topColor: Color.cyan, bottomColor: Color.orange,
            topLabel: "↓", bottomLabel: "↑",
            topCurrent: Draw.formatBytesPerSec(net.rxBytesPerSec),
            bottomCurrent: Draw.formatBytesPerSec(net.txBytesPerSec))
    }

    // MARK: - Memory Panel

    private func renderMemory(_ ctx: CGContext, mem: MemorySnapshot) {
        let x = Layout.panelX(2)
        let pw = Layout.panelWidth
        let py = Layout.panelY
        let totalGB = Double(mem.total) / (1024 * 1024 * 1024)
        let usedGB = Double(mem.total - mem.available) / (1024 * 1024 * 1024)
        let pct = mem.percent

        Draw.panel(ctx, x: x, y: py, w: pw, h: Layout.panelHeight, accent: Color.green)
        Draw.text(ctx, "MEMORY", x: x + 20, y: py + 14,
                  font: Fonts.system(24, weight: .bold), color: Color.green)
        Draw.text(ctx, String(format: "%.0f GB", totalGB), x: x + pw - 75, y: py + 16,
                  font: Fonts.system(18), color: Color.textD)

        // Arc gauge — length = used% (utilization gauge), COLOR = macOS memory pressure.
        // A Mac using RAM as cache (high used%, low pressure) is healthy → stays green.
        let gcx = x + 100, gcy = py + 138
        Draw.arcGauge(ctx, cx: gcx, cy: gcy, radius: 70,
                      percent: pct,
                      color: Color.forPressure(mem.pressure),
                      colorDark: Color.forPressureDark(mem.pressure), thickness: 13)
        Draw.centeredText(ctx, String(format: "%.0f", pct), cx: gcx, y: gcy - 28,
                          font: Fonts.system(50, weight: .bold), color: Color.textW)
        Draw.centeredText(ctx, "%", cx: gcx, y: gcy + 24,
                          font: Fonts.system(20), color: Color.textS)

        // Breakdown
        let rx = x + 194
        let rw = pw - 218
        var ry = py + 48

        Draw.text(ctx, "Breakdown", x: rx, y: ry,
                  font: Fonts.system(18), color: Color.textL)
        ry += 28

        let activeGB = Double(mem.active) / (1024 * 1024 * 1024)
        let wiredGB = Double(mem.wired) / (1024 * 1024 * 1024)
        let compressedGB = Double(mem.compressed) / (1024 * 1024 * 1024)
        let availGB = Double(mem.available) / (1024 * 1024 * 1024)

        let items: [(String, Double, CGColor)] = [
            ("Active", activeGB, Color.green),
            ("Wired", wiredGB, Color.orange),
            ("Compressed", compressedGB, Color.purple),
            ("Available", availGB, Color.cyan),
        ]
        for (label, val, color) in items {
            // Value is right-aligned to the bar end; the label shrinks only when the
            // pair would collide ("Compressed" + "27.8G" exceeds the column at 19 pt).
            let valueText = val >= 100 ? String(format: "%.0fG", val) : String(format: "%.1fG", val)
            let valueFont = Fonts.system(19)
            let room = rw - Draw.textWidth(valueText, font: valueFont) - 8
            var labelSize: CGFloat = 19
            while labelSize > 14 && Draw.textWidth(label, font: Fonts.system(labelSize)) > room {
                labelSize -= 1
            }
            Draw.text(ctx, label, x: rx, y: ry + Int(19 - labelSize),
                      font: Fonts.system(labelSize), color: Color.textL)
            Draw.rightText(ctx, valueText, rightX: rx + rw, y: ry,
                           font: valueFont, color: Color.textS)
            Draw.bar(ctx, x: rx, y: ry + 24, w: rw, h: 10,
                     percent: val / totalGB * 100, color: color)
            ry += 48
        }

        // Swap block — bottom. In/out mirror chart (out↑ / in↓) like Network & Disk I/O,
        // so all three trend blocks share one visual language. The always-drawn center
        // axis signals "monitored" even when idle; N/A signals a real read failure.
        // Severity color is driven by total ACTIVITY (not size): parked swap stays green.
        let swapDividerY = py + Layout.panelHeight - 120
        let swapX = x + 16
        let swapW = pw - 32
        Draw.line(ctx, from: CGPoint(x: swapX, y: swapDividerY),
                  to: CGPoint(x: swapX + swapW, y: swapDividerY), color: Color.border)
        Draw.text(ctx, "Swap", x: swapX, y: swapDividerY + 4,
                  font: Fonts.system(17, weight: .medium), color: Color.textL)

        if !mem.swapAvailable {
            // Monitoring FAILURE — visibly distinct from a healthy idle swap (no chart)
            let naFont = Fonts.system(17, weight: .semibold)
            let naW = ("N/A" as NSString).size(withAttributes: [.font: naFont]).width
            Draw.text(ctx, "N/A", x: Int(CGFloat(swapX + swapW) - naW), y: swapDividerY + 4,
                      font: naFont, color: Color.textD)
            Draw.text(ctx, "monitoring unavailable", x: swapX, y: swapDividerY + 40,
                      font: Fonts.system(15), color: Color.textD)
        } else {
            // Used size on the header line (right-aligned, white). Total dynamic → show used only.
            let swapUsedG = Double(mem.swapUsed) / (1024 * 1024 * 1024)
            let sizeFont = Fonts.system(17, weight: .semibold)
            let sizeStr = String(format: "%.1f GB", swapUsedG)
            let sizeW = (sizeStr as NSString).size(withAttributes: [.font: sizeFont]).width
            Draw.text(ctx, sizeStr, x: Int(CGFloat(swapX + swapW) - sizeW), y: swapDividerY + 4,
                      font: sizeFont, color: Color.textW)

            // Severity color by total activity (in+out)
            let total = mem.swapInPerSec + mem.swapOutPerSec
            let swapColor: CGColor = total < 256_000 ? Color.green
                : (total < 10_000_000 ? Color.orange : Color.red)

            let chartY = swapDividerY + 22
            let chartH = py + Layout.panelHeight - chartY - 6
            Draw.mirrorBarChart(ctx,
                topValues: swapOutHistory, bottomValues: swapInHistory,
                x: swapX, y: chartY, w: swapW, h: chartH,
                topColor: swapColor, bottomColor: swapColor,
                topLabel: "out", bottomLabel: "in",
                topCurrent: Draw.formatBytesPerSec(mem.swapOutPerSec),
                bottomCurrent: Draw.formatBytesPerSec(mem.swapInPerSec))
        }
    }

    // MARK: - Disk Panel

    private func renderDisk(_ ctx: CGContext, disk: DiskSnapshot, diskIO: DiskIOSnapshot) {
        let x = Layout.panelX(3)
        let pw = Layout.panelWidth
        let py = Layout.panelY

        Draw.panel(ctx, x: x, y: py, w: pw, h: Layout.panelHeight, accent: Color.orange)
        Draw.text(ctx, "DISK", x: x + 20, y: py + 14,
                  font: Fonts.system(24, weight: .bold), color: Color.orange)

        if let ext = disk.external {
            // Two drives: one compact row each (small gauge + name/total + Used/Free).
            renderVolumeRow(ctx, x: x, y: py + 52, name: disk.name, mounted: true,
                            percent: disk.percent, totalGB: disk.totalGB,
                            usedGB: disk.usedGB, freeGB: disk.freeGB)
            Draw.line(ctx, from: CGPoint(x: x + 12, y: py + 190),
                      to: CGPoint(x: x + pw - 12, y: py + 190), color: Color.border)
            renderVolumeRow(ctx, x: x, y: py + 200, name: ext.name, mounted: ext.mounted,
                            percent: ext.percent, totalGB: ext.totalGB,
                            usedGB: ext.usedGB, freeGB: ext.freeGB)
        } else {
            let dpct = disk.percent
            Draw.text(ctx, String(format: "%.0f GB", disk.totalGB), x: x + pw - 85, y: py + 16,
                      font: Fonts.system(18), color: Color.textD)

            // Arc gauge
            let gcx = x + 100, gcy = py + 138
            Draw.arcGauge(ctx, cx: gcx, cy: gcy, radius: 70,
                          percent: dpct,
                          color: Color.forPercent(dpct),
                          colorDark: Color.forPercentDark(dpct), thickness: 13)
            Draw.centeredText(ctx, String(format: "%.0f", dpct), cx: gcx, y: gcy - 28,
                              font: Fonts.system(50, weight: .bold), color: Color.textW)
            Draw.centeredText(ctx, "%", cx: gcx, y: gcy + 24,
                              font: Fonts.system(20), color: Color.textS)

            // Details
            let rx = x + 194
            let rw = pw - 218
            var ry = py + 48

            Draw.text(ctx, "Storage", x: rx, y: ry,
                      font: Fonts.system(18), color: Color.textL)
            ry += 30

            let diskItems: [(String, Double, CGColor)] = [
                ("Used", disk.usedGB, Color.orange),
                ("Free", disk.freeGB, Color.green),
            ]
            for (label, val, color) in diskItems {
                Draw.text(ctx, label, x: rx, y: ry,
                          font: Fonts.system(22), color: Color.textL)
                Draw.text(ctx, String(format: "%.0f GB", val), x: rx + rw - 80, y: ry,
                          font: Fonts.system(22), color: Color.textS)
                Draw.bar(ctx, x: rx, y: ry + 30, w: rw, h: 12,
                         percent: disk.totalGB > 0 ? val / disk.totalGB * 100 : 0, color: color)
                ry += 62
            }
        }

        // Disk I/O mirror bar chart — same divider/chart size as Network
        let ioDividerY = py + Layout.panelHeight - 120  // same as Network
        let ioChartY = ioDividerY + 22
        let ioX = x + 12
        let ioW = pw - 24
        let ioChartH = py + Layout.panelHeight - ioChartY - 6

        Draw.line(ctx, from: CGPoint(x: ioX, y: ioDividerY),
                  to: CGPoint(x: ioX + ioW, y: ioDividerY), color: Color.border)
        Draw.text(ctx, "I/O", x: ioX, y: ioDividerY + 4,
                  font: Fonts.system(17, weight: .medium), color: Color.textL)
        Draw.mirrorBarChart(ctx,
            topValues: diskReadHistory, bottomValues: diskWriteHistory,
            x: ioX, y: ioChartY, w: ioW, h: ioChartH,
            topColor: Color.green, bottomColor: Color.orange,
            topLabel: "R", bottomLabel: "W",
            topCurrent: Draw.formatBytesPerSec(diskIO.readBytesPerSec),
            bottomCurrent: Draw.formatBytesPerSec(diskIO.writeBytesPerSec))

        // With an external disk selected: per-drive split, right-aligned on the R and W
        // label lines (the chart and the totals on the left stay the combined figures).
        // Fixed columns so "Int"/"Ext" never shift as the numbers change width:
        // each value is right-aligned in a slot sized for the widest value (999.9M).
        if let split = diskIO.perDrive {
            let font = Fonts.system(15)
            let valW = Draw.textWidth("999.9M", font: font)
            let extValR = ioX + ioW
            let extLblX = extValR - valW - 6 - Draw.textWidth("Ext", font: font)
            let intValR = extLblX - 16
            let intLblX = intValR - valW - 6 - Draw.textWidth("Int", font: font)
            let rows: [(Int, Double, Double)] = [
                (ioChartY, split.internalRead, split.externalRead),
                (ioChartY + ioChartH - 16, split.internalWrite, split.externalWrite),
            ]
            for (ty, intVal, extVal) in rows {
                Draw.text(ctx, "Int", x: intLblX, y: ty, font: font, color: Color.textD)
                Draw.rightText(ctx, Self.compactRate(intVal), rightX: intValR, y: ty,
                               font: font, color: Color.textS)
                Draw.text(ctx, "Ext", x: extLblX, y: ty, font: font, color: Color.textD)
                Draw.rightText(ctx, Self.compactRate(extVal), rightX: extValR, y: ty,
                               font: font, color: Color.textS)
            }
        }
    }

    /// Short rate for the per-drive split: 20.1M, 512K, 0 (bytes per second).
    private static func compactRate(_ bps: Double) -> String {
        if bps >= 1e9 { return String(format: "%.1fG", bps / 1e9) }
        if bps >= 1e6 { return String(format: "%.1fM", bps / 1e6) }
        if bps >= 1e3 { return String(format: "%.0fK", bps / 1e3) }
        return "0"
    }

    /// One drive in the two-drive DISK layout, 130 px tall starting at `y`.
    private func renderVolumeRow(_ ctx: CGContext, x: Int, y: Int, name: String, mounted: Bool,
                                 percent: Double, totalGB: Double, usedGB: Double, freeGB: Double) {
        let pw = Layout.panelWidth
        let gcx = x + 72, gcy = y + 66
        Draw.arcGauge(ctx, cx: gcx, cy: gcy, radius: 50,
                      percent: mounted ? percent : 0,
                      color: Color.forPercent(percent),
                      colorDark: Color.forPercentDark(percent), thickness: 10)
        Draw.centeredText(ctx, mounted ? String(format: "%.0f%%", percent) : "—",
                          cx: gcx, y: gcy - 18,
                          font: Fonts.system(30, weight: .bold), color: Color.textW)

        let rx = x + 140
        let rw = pw - 140 - 20
        let fmt: (Double) -> String = { gb in
            gb >= 1000 ? String(format: "%.1f TB", gb / 1000) : String(format: "%.0f GB", gb)
        }

        // Name (shrunk / truncated to leave room for the total on the right)
        let totalText = mounted ? fmt(totalGB) : ""
        let totalFont = Fonts.system(17)
        let room = rw - (totalText.isEmpty ? 0 : Draw.textWidth(totalText, font: totalFont) + 8)
        var label = name
        var size: CGFloat = 19
        while size > 14 && Draw.textWidth(label, font: Fonts.system(size, weight: .medium)) > room {
            size -= 1
        }
        while label.count > 1 && Draw.textWidth(label, font: Fonts.system(size, weight: .medium)) > room {
            label = String(label.dropLast(2)) + "…"
        }
        Draw.text(ctx, label, x: rx, y: y + 6 + Int(19 - size),
                  font: Fonts.system(size, weight: .medium),
                  color: mounted ? Color.textL : Color.orange)
        if mounted {
            Draw.rightText(ctx, totalText, rightX: rx + rw, y: y + 8, font: totalFont, color: Color.textD)
        }

        guard mounted else {
            Draw.text(ctx, "Not connected", x: rx, y: y + 46,
                      font: Fonts.system(19), color: Color.textD)
            return
        }
        let rows: [(String, Double, CGColor)] = [
            ("Used", usedGB, Color.orange),
            ("Free", freeGB, Color.green),
        ]
        var ry = y + 38
        for (lbl, val, color) in rows {
            Draw.text(ctx, lbl, x: rx, y: ry, font: Fonts.system(19), color: Color.textL)
            Draw.rightText(ctx, fmt(val), rightX: rx + rw, y: ry,
                           font: Fonts.system(19), color: Color.textS)
            Draw.bar(ctx, x: rx, y: ry + 26, w: rw, h: 8,
                     percent: totalGB > 0 ? val / totalGB * 100 : 0, color: color)
            ry += 46
        }
    }

    // MARK: - System Panel

    private func renderSystem(_ ctx: CGContext, bat: BatterySnapshot, sys: SystemSnapshot) {
        let x = Layout.panelX(4)
        let pw = Layout.panelWidth
        let py = Layout.panelY

        Draw.panel(ctx, x: x, y: py, w: pw, h: Layout.panelHeight, accent: Color.cyan)
        Draw.text(ctx, "SYSTEM", x: x + 20, y: py + 14,
                  font: Fonts.system(24, weight: .bold), color: Color.cyan)

        // Clock
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let timeStr = formatter.string(from: Date())
        Draw.text(ctx, timeStr, x: x + 16, y: py + 48,
                  font: Fonts.system(56, weight: .medium), color: Color.textW)

        // Date
        formatter.locale = Locale(identifier: "en_US")
        formatter.dateFormat = "yyyy-MM-dd"
        let dateStr = formatter.string(from: Date())
        Draw.text(ctx, dateStr, x: x + 20, y: py + 130,
                  font: Fonts.system(24), color: Color.textS)

        formatter.dateFormat = "EEEE"
        let dayStr = formatter.string(from: Date())
        Draw.text(ctx, dayStr, x: x + 20, y: py + 160,
                  font: Fonts.system(20), color: Color.textL)

        // Divider
        // Context is already flipped (top-left origin) — same as the GPU/Memory dividers.
        Draw.line(ctx, from: CGPoint(x: x + 16, y: py + 192),
                  to: CGPoint(x: x + pw - 16, y: py + 192),
                  color: Color.border)

        // System info
        var ry = py + 208
        let rx = x + 20
        let rw = pw - 40

        // Uptime
        let days = sys.uptimeSeconds / 86400
        let hours = (sys.uptimeSeconds % 86400) / 3600
        let mins = (sys.uptimeSeconds % 3600) / 60
        Draw.text(ctx, "Uptime", x: rx, y: ry,
                  font: Fonts.system(19), color: Color.textL)
        Draw.rightText(ctx, "\(days)d \(hours)h \(mins)m", rightX: rx + rw, y: ry,
                  font: Fonts.system(19), color: Color.textS)
        ry += 32

        // Processes
        Draw.text(ctx, "Processes", x: rx, y: ry,
                  font: Fonts.system(19), color: Color.textL)
        Draw.rightText(ctx, "\(sys.processCount)", rightX: rx + rw, y: ry,
                  font: Fonts.system(19), color: Color.textS)
        ry += 32

        // Load average (from CPU — re-collect quickly)
        var loadavg: [Double] = [0, 0, 0]
        getloadavg(&loadavg, 3)
        Draw.text(ctx, "Load Avg", x: rx, y: ry,
                  font: Fonts.system(19), color: Color.textL)
        Draw.rightText(ctx, String(format: "%.1f / %.1f / %.1f", loadavg[0], loadavg[1], loadavg[2]),
                  rightX: rx + rw, y: ry,
                  font: Fonts.system(19), color: Color.textS)
        ry += 32

        // Battery
        if bat.isPresent {
            let color = bat.isCharging ? Color.green : (bat.percent > 20 ? Color.orange : Color.red)
            let status = "\(bat.percent)% \(bat.isCharging ? "Charging" : "Battery")"
            Draw.text(ctx, "Battery", x: rx, y: ry,
                      font: Fonts.system(19), color: Color.textL)
            Draw.rightText(ctx, status, rightX: rx + rw, y: ry,
                      font: Fonts.system(19), color: color)
            ry += 26
            Draw.bar(ctx, x: rx, y: ry, w: rw, h: 10,
                     percent: Double(bat.percent), color: color)
        }

        // MacTR's own cost, pinned to the card bottom so the position does not
        // depend on whether a battery row exists. Shown so a monitor that is
        // itself part of the load can be seen as such rather than suspected.
        let rowH = 28
        let memY = py + Layout.panelHeight - 38
        let cpuY = memY - rowH
        let headY = cpuY - rowH
        Draw.line(ctx, from: CGPoint(x: x + 16, y: headY - 8),
                  to: CGPoint(x: x + pw - 16, y: headY - 8),
                  color: Color.border)
        let selfFont = Fonts.system(17)
        Draw.text(ctx, "MacTR Process Load", x: rx, y: headY,
                  font: Fonts.system(17, weight: .medium), color: Color.textL)
        let cpuText: String = {
            let own = String(format: "%.1f%% (Core)", sys.selfCPUPercent)
            guard let share = sys.selfShareOfLoad else { return own }
            return own + String(format: " · %.1f%% (System)", share)
        }()
        let cpuColor = sys.selfCPUPercent >= 10 ? Color.orange : Color.textS
        Draw.text(ctx, "CPU", x: rx, y: cpuY, font: selfFont, color: Color.textD)
        Draw.rightText(ctx, cpuText, rightX: rx + rw, y: cpuY,
                       font: selfFont, color: cpuColor)
        Draw.text(ctx, "Mem", x: rx, y: memY, font: selfFont, color: Color.textD)
        Draw.rightText(ctx, String(format: "%.0f MB", Double(sys.selfFootprintBytes) / 1_048_576),
                       rightX: rx + rw, y: memY,
                       font: selfFont, color: Color.textS)
    }
}
