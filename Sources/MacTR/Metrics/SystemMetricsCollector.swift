// SystemMetricsCollector.swift — Native macOS system metrics collection
//
// Replaces Python psutil calls with native Mach/IOKit/sysctl APIs.
// All metrics are collected synchronously — caller should run off main thread.

import CThermalSensor
import Darwin
import Foundation
import IOKit
import IOKit.ps

// MARK: - Data Structures

/// CPU load severity. Derived from the DISTRIBUTION of per-core load, never from
/// the arithmetic mean — 2 saturated cores out of 10 move the mean by at most 20pp,
/// so a mean-based threshold structurally cannot detect core saturation (§2-B).
enum CPUSeverity: Int, Sendable, Comparable {
    case normal = 0
    case warning = 1
    case critical = 2
    static func < (a: CPUSeverity, b: CPUSeverity) -> Bool { a.rawValue < b.rawValue }
}

enum CPUThresholds {
    /// A core at or above this is "saturated".
    static let saturated: Double = 80
    /// Hysteresis release point — must fall below this to clear (prevents flapping at 80).
    static let release: Double = 70
    /// Saturation lasting at least this long is chronic, not a benign spike.
    /// Overridable via `MACTR_CHRONIC_SECONDS` so promotion/alerting can be verified
    /// in seconds rather than by waiting an hour (§5.6).
    static let chronic: TimeInterval = {
        if let s = ProcessInfo.processInfo.environment["MACTR_CHRONIC_SECONDS"],
           let v = TimeInterval(s) { return v }
        return 3600  // 1 hour
    }()
}

struct CPUSnapshot: Sendable {
    let perCore: [Double]  // percentage per core — index 0..<eCoreCount are E-cores
    let total: Double      // arithmetic mean — GAUGE ONLY, never for severity (§2-B)
    let loadAvg: (Double, Double, Double)
    let pCoreCount: Int    // performance cores (rest are efficiency)

    // §4.2 — distribution, so saturation cannot hide behind the mean
    let maxCore: Double        // busiest single core
    let saturatedCount: Int    // cores >= CPUThresholds.saturated
    let pCoreAvg: Double
    let eCoreAvg: Double

    // §4.3 — per-core high-load start times (absent = not in high-load state)
    let coreHighLoadSince: [Int: Date]

    var eCoreCount: Int { max(perCore.count - pCoreCount, 0) }

    /// How long core `i` has been continuously in high-load state.
    func highLoadDuration(_ i: Int, now: Date = Date()) -> TimeInterval? {
        guard let since = coreHighLoadSince[i] else { return nil }
        return now.timeIntervalSince(since)
    }

    /// Longest running saturation across all cores — the "is this chronic?" signal.
    func longestHighLoad(now: Date = Date()) -> TimeInterval {
        coreHighLoadSince.values.map { now.timeIntervalSince($0) }.max() ?? 0
    }

    /// Severity from distribution + persistence (§2-B). The mean plays no part.
    func severity(now: Date = Date()) -> CPUSeverity {
        guard !perCore.isEmpty else { return .normal }
        // Widespread saturation is critical regardless of how long it has run.
        if saturatedCount >= max(perCore.count / 2, 1) { return .critical }
        guard saturatedCount >= 1 else { return .normal }
        // A single saturated core: benign spike vs chronic load is decided by duration.
        return longestHighLoad(now: now) >= CPUThresholds.chronic ? .critical : .warning
    }
}

struct MemorySnapshot: Sendable {
    let total: UInt64      // bytes
    let active: UInt64
    let wired: UInt64
    let compressed: UInt64
    let available: UInt64
    let swapUsed: UInt64
    let swapTotal: UInt64
    let swapInPerSec: Double        // bytes/sec — pages read FROM swap (disk→memory)
    let swapOutPerSec: Double       // bytes/sec — pages written TO swap (memory→disk)
    let swapAvailable: Bool         // false = 수집 실패(장애). idle(0)와 구분용
    let pressure: Int               // kern.memorystatus_vm_pressure_level: 1=normal 2=warn 4=critical
    var percent: Double { Double(total - available) / Double(total) * 100 }
}

struct GPUSnapshot: Sendable {
    let name: String
    let cores: Int
    let deviceUtil: Int    // percentage
    let rendererUtil: Int
    let tilerUtil: Int
    let memUsedMB: Int
    let memAllocMB: Int
}

struct DiskSnapshot: Sendable {
    let totalGB: Double
    let usedGB: Double
    let freeGB: Double
    /// Startup volume name (e.g. "Macintosh HD").
    var name: String = "Storage"
    /// External drives chosen in Settings, in display order (empty when off).
    var externals: [ExternalDisk] = []
    /// First external drive — the single-external layout and existing callers use this.
    var external: ExternalDisk? {
        get { externals.first }
        set { externals = newValue.map { [$0] } ?? [] }
    }
    var percent: Double { totalGB > 0 ? usedGB / totalGB * 100 : 0 }
}

/// The optional external drive shown under the startup disk.
struct ExternalDisk: Sendable {
    let name: String
    /// false while the chosen drive is unplugged — the panel keeps its row and says so.
    let mounted: Bool
    var totalGB: Double = 0
    var usedGB: Double = 0
    var freeGB: Double = 0
    var percent: Double { totalGB > 0 ? usedGB / totalGB * 100 : 0 }
}

// MARK: - Disk volume selection

/// A mounted local volume the DISK panel can show.
struct DiskVolume: Identifiable, Hashable, Sendable {
    let uuid: String
    let name: String
    let path: String
    let totalGB: Double
    let isRoot: Bool
    var id: String { uuid }
}

/// The optional extra volume the DISK panel shows under the startup disk. Stored by volume
/// UUID (stable across remounts and renames); empty = option off. The name is kept only
/// to tell the user which drive is missing while it is unplugged.
enum DiskSelection {
    /// Ordered list of chosen external volumes, stored as [[uuid, name]].
    static let listKey = "diskVolumes"
    /// 1.3.21–1.3.24 single-drive keys: still read for migration, and kept equal to the
    /// first choice so an older build (after a downgrade) still shows one drive.
    static let uuidKey = "diskVolumeUUID"
    static let nameKey = "diskVolumeName"

    struct Choice: Hashable, Sendable { let uuid: String; let name: String }

    static var selected: [Choice] {
        let d = UserDefaults.standard
        if let raw = d.array(forKey: listKey) as? [[String]] {
            return raw.compactMap { $0.count == 2 ? Choice(uuid: $0[0], name: $0[1]) : nil }
        }
        if let u = d.string(forKey: uuidKey), !u.isEmpty {
            return [Choice(uuid: u, name: d.string(forKey: nameKey) ?? "")]
        }
        return []
    }

    /// Changes whenever the selection changes (the metrics loop re-measures on it).
    static var signature: String { selected.map(\.uuid).joined(separator: ",") }

    static func setSelected(_ list: [Choice]) {
        let d = UserDefaults.standard
        d.set(list.map { [$0.uuid, $0.name] }, forKey: listKey)
        if let first = list.first {
            d.set(first.uuid, forKey: uuidKey); d.set(first.name, forKey: nameKey)
        } else {
            d.removeObject(forKey: uuidKey); d.removeObject(forKey: nameKey)
        }
    }

    private static let keys: [URLResourceKey] = [
        .volumeUUIDStringKey, .volumeLocalizedNameKey, .volumeIsRootFileSystemKey,
        .volumeIsLocalKey, .volumeIsBrowsableKey, .volumeTotalCapacityKey,
    ]

    /// Mounted, user-visible local volumes: the startup disk first, then the rest
    /// (external drives, extra internal volumes). Network shares are excluded — their
    /// capacity calls can block on the network.
    static func availableVolumes() -> [DiskVolume] {
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        var result: [DiskVolume] = []
        for url in urls {
            guard let v = try? url.resourceValues(forKeys: Set(keys)),
                  v.volumeIsLocal == true, v.volumeIsBrowsable != false,
                  let uuid = v.volumeUUIDString
            else { continue }
            result.append(DiskVolume(
                uuid: uuid,
                name: v.volumeLocalizedName ?? url.lastPathComponent,
                path: url.path,
                totalGB: Double(v.volumeTotalCapacity ?? 0) / 1e9,
                isRoot: v.volumeIsRootFileSystem == true))
        }
        return result.sorted { ($0.isRoot ? 0 : 1, $0.name) < ($1.isRoot ? 0 : 1, $1.name) }
    }
}

struct NetworkSnapshot: Sendable {
    let rxBytesPerSec: Double
    let txBytesPerSec: Double
}

struct DiskIOSnapshot: Sendable {
    let readBytesPerSec: Double
    let writeBytesPerSec: Double
    /// Per-drive split, filled only while external disks are selected in Settings.
    var perDrive: DiskIOSplit? = nil
}

/// Read/write rates of the startup drive and of the selected external drives (summed).
struct DiskIOSplit: Sendable {
    let internalRead: Double
    let internalWrite: Double
    let externalRead: Double
    let externalWrite: Double
}

struct TemperatureSnapshot: Sendable {
    let cpuTemp: Double?       // °C, nil if unavailable
    let gpuTemp: Double?       // °C, nil if unavailable
    let thermalState: Int      // 0=nominal, 1=fair, 2=serious, 3=critical
}

struct BatterySnapshot: Sendable {
    let percent: Int
    let isCharging: Bool
    let isPresent: Bool
}

struct SystemSnapshot: Sendable {
    let uptimeSeconds: Int
    let processCount: Int
    /// MacTR's own CPU, in percent of ONE core (Activity Monitor convention).
    var selfCPUPercent: Double = 0
    /// MacTR's share of all CPU work currently done on the machine (0–100).
    /// nil until the first measurement window closes or when the system is idle.
    var selfShareOfLoad: Double? = nil
    /// MacTR's physical memory footprint (same figure Activity Monitor shows).
    var selfFootprintBytes: UInt64 = 0
}

// MARK: - Collector

final class SystemMetricsCollector: @unchecked Sendable {

    // Previous CPU ticks for delta calculation
    private var prevTicks: [(user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)] = []

    // Self-load measurement window (MacTR's own CPU vs. whole-machine busy time)
    private var prevSelfCPUSeconds: Double = 0
    private var prevSelfWall: Date?
    private var prevHostTicks: (UInt32, UInt32, UInt32, UInt32) = (0, 0, 0, 0)
    private var lastSelfCPU: Double = 0
    private var lastSelfShare: Double?

    // Previous network bytes for delta calculation
    private var prevNetRx: UInt64 = 0
    private var prevNetTx: UInt64 = 0
    private var prevNetTime: Date?

    // Previous disk IO bytes for delta calculation
    private var prevDiskRead: UInt64 = 0
    private var prevDiskWrite: UInt64 = 0
    private var prevDiskTime: Date?
    /// Physical drives (IOBlockStorageDriver registry IDs) behind "/" and the selected
    /// external volume — refreshed by collectDisk(), used by collectDiskIO() for the split.
    private var rootIODriverID: UInt64?
    /// Physical drives of the chosen external volumes (several volumes can share one).
    private var extIODriverIDs: Set<UInt64> = []
    private var prevDriverBytes: [UInt64: (read: UInt64, write: UInt64)] = [:]

    // Previous swap counters for activity rate calculation
    private var prevSwapIns: UInt64 = 0
    private var prevSwapOuts: UInt64 = 0
    private var prevSwapTime: Date?

    // §4.3 — per-core saturation start times, carried across samples
    private var coreHighLoadSince: [Int: Date] = [:]

    // SMC connection for temperature
    private var smcConn: io_connect_t = 0
    private var smcOpened = false
    private var smcLogOnce = true

    // MARK: - CPU

    func collectCPU() -> CPUSnapshot {
        var numCPU: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numCPUInfo: mach_msg_type_number_t = 0

        let result = host_processor_info(
            mach_host_self(),
            PROCESSOR_CPU_LOAD_INFO,
            &numCPU, &cpuInfo, &numCPUInfo)

        guard result == KERN_SUCCESS, let info = cpuInfo else {
            return CPUSnapshot(perCore: [], total: 0, loadAvg: (0, 0, 0), pCoreCount: 0,
                               maxCore: 0, saturatedCount: 0, pCoreAvg: 0, eCoreAvg: 0,
                               coreHighLoadSince: [:])
        }

        defer {
            vm_deallocate(mach_task_self_,
                          vm_address_t(bitPattern: info),
                          vm_size_t(numCPUInfo) * vm_size_t(MemoryLayout<Int32>.stride))
        }

        var perCore: [Double] = []
        var newTicks: [(user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)] = []

        for i in 0..<Int(numCPU) {
            let base = Int(CPU_STATE_MAX) * i
            let user = UInt64(info[base + Int(CPU_STATE_USER)])
            let system = UInt64(info[base + Int(CPU_STATE_SYSTEM)])
            let idle = UInt64(info[base + Int(CPU_STATE_IDLE)])
            let nice = UInt64(info[base + Int(CPU_STATE_NICE)])

            newTicks.append((user, system, idle, nice))

            if i < prevTicks.count {
                let du = user - prevTicks[i].user
                let ds = system - prevTicks[i].system
                let di = idle - prevTicks[i].idle
                let dn = nice - prevTicks[i].nice
                let total = du + ds + di + dn
                let pct = total > 0 ? Double(du + ds + dn) / Double(total) * 100 : 0
                perCore.append(pct)
            } else {
                perCore.append(0)
            }
        }

        prevTicks = newTicks

        let total = perCore.isEmpty ? 0 : perCore.reduce(0, +) / Double(perCore.count)

        var loadavg: [Double] = [0, 0, 0]
        getloadavg(&loadavg, 3)

        // P-core count via sysctl (Apple Silicon)
        var pCores: Int32 = 0
        var pSize = MemoryLayout<Int32>.size
        sysctlbyname("hw.perflevel0.logicalcpu", &pCores, &pSize, nil, 0)
        // If sysctl fails (Intel), assume all cores are P-cores
        let pCount = pCores > 0 ? Int(pCores) : perCore.count

        // §4.3 — track how long each core has been saturated. Hysteresis: enter at
        // `saturated`, clear only below `release`, so a core hovering at the threshold
        // doesn't reset its timer every tick and lose the chronic signal.
        // Counters only, no subprocess — safe for the metrics hot path.
        let now = Date()
        for (i, pct) in perCore.enumerated() {
            if pct >= CPUThresholds.saturated {
                if coreHighLoadSince[i] == nil { coreHighLoadSince[i] = now }
            } else if pct < CPUThresholds.release {
                coreHighLoadSince[i] = nil
            }
        }
        // Drop entries for cores that no longer exist (core count can change).
        coreHighLoadSince = coreHighLoadSince.filter { $0.key < perCore.count }

        // §4.2 — distribution. Which indices are E vs P comes from the device tree
        // (CoreTopology), not from position, so these averages stay correct on any
        // core layout rather than only where efficiency cores happen to come first.
        let eIdx = CoreTopology.eCoreIndices.filter { $0 < perCore.count }
        let pIdx = CoreTopology.pCoreIndices.filter { $0 < perCore.count }
        let eAvg = eIdx.isEmpty ? 0 : eIdx.reduce(0.0) { $0 + perCore[$1] } / Double(eIdx.count)
        let pAvg = pIdx.isEmpty ? 0 : pIdx.reduce(0.0) { $0 + perCore[$1] } / Double(pIdx.count)

        return CPUSnapshot(
            perCore: perCore, total: total,
            loadAvg: (loadavg[0], loadavg[1], loadavg[2]),
            pCoreCount: pCount,
            maxCore: perCore.max() ?? 0,
            saturatedCount: perCore.filter { $0 >= CPUThresholds.saturated }.count,
            pCoreAvg: pAvg, eCoreAvg: eAvg,
            coreHighLoadSince: coreHighLoadSince)
    }

    // MARK: - Memory

    func collectMemory() -> MemorySnapshot {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)

        let result = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }

        let pageSize = UInt64(getpagesize())

        guard result == KERN_SUCCESS else {
            return MemorySnapshot(total: 0, active: 0, wired: 0, compressed: 0,
                                  available: 0, swapUsed: 0, swapTotal: 0,
                                  swapInPerSec: 0, swapOutPerSec: 0, swapAvailable: false,
                                  pressure: 1)
        }

        // Total RAM via sysctl
        var totalRAM: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        sysctlbyname("hw.memsize", &totalRAM, &size, nil, 0)

        let active = UInt64(stats.active_count) * pageSize
        let wired = UInt64(stats.wire_count) * pageSize
        let compressed = UInt64(stats.compressor_page_count) * pageSize
        let free = UInt64(stats.free_count) * pageSize
        let inactive = UInt64(stats.inactive_count) * pageSize
        let available = free + inactive

        // Swap size via sysctl (xsu_total is dynamic on macOS — grows on demand).
        // ret == 0 means the read succeeded even when swap is 0 (genuine idle);
        // a non-zero return means monitoring is unavailable (distinct from idle).
        var swapUsage = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        let swapRet = sysctlbyname("vm.swapusage", &swapUsage, &swapSize, nil, 0)

        // Swap activity — swapins/swapouts are cumulative page counts in the same
        // vm_statistics64 already read above (no extra syscall). Delta × pageSize = bytes/sec.
        // Tracked separately for the in/out mirror chart. Performance signal is the RATE:
        // large-but-idle swap is fine, active swapping hurts.
        let now = Date()
        var swapIn: Double = 0
        var swapOut: Double = 0
        let curIns = stats.swapins
        let curOuts = stats.swapouts
        if let prevTime = prevSwapTime {
            let elapsed = now.timeIntervalSince(prevTime)
            if elapsed > 0 && (prevSwapIns > 0 || prevSwapOuts > 0) {
                let dIns = curIns >= prevSwapIns ? curIns - prevSwapIns : 0
                let dOuts = curOuts >= prevSwapOuts ? curOuts - prevSwapOuts : 0
                swapIn = Double(dIns) * Double(pageSize) / elapsed
                swapOut = Double(dOuts) * Double(pageSize) / elapsed
            }
        }
        prevSwapIns = curIns
        prevSwapOuts = curOuts
        prevSwapTime = now

        // Memory pressure — macOS' authoritative signal (same source as Activity Monitor's
        // pressure graph). 1=normal 2=warn 4=critical. This is severity; used% is just the gauge.
        var pressureLevel: Int32 = 1
        var pressureSize = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &pressureLevel, &pressureSize, nil, 0)

        return MemorySnapshot(
            total: totalRAM, active: active, wired: wired,
            compressed: compressed, available: available,
            swapUsed: UInt64(swapUsage.xsu_used),
            swapTotal: UInt64(swapUsage.xsu_total),
            swapInPerSec: swapIn, swapOutPerSec: swapOut,
            swapAvailable: swapRet == 0,
            pressure: Int(pressureLevel))
    }

    // MARK: - GPU (via ioreg)

    func collectGPU() -> GPUSnapshot {
        var result = GPUSnapshot(
            name: "GPU", cores: 0, deviceUtil: 0, rendererUtil: 0,
            tilerUtil: 0, memUsedMB: 0, memAllocMB: 0)

        let matching = IOServiceMatching("IOAccelerator")
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS
        else { return result }
        defer { IOObjectRelease(iterator) }

        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer { IOObjectRelease(service); service = IOIteratorNext(iterator) }

            var props: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0)
                    == KERN_SUCCESS,
                  let dict = props?.takeRetainedValue() as? [String: Any]
            else { continue }

            // GPU stats are inside "PerformanceStatistics" sub-dictionary
            let perfStats = dict["PerformanceStatistics"] as? [String: Any] ?? dict

            let cores = dict["gpu-core-count"] as? Int ?? 0
            let device = perfStats["Device Utilization %"] as? Int ?? 0
            let renderer = perfStats["Renderer Utilization %"] as? Int ?? 0
            let tiler = perfStats["Tiler Utilization %"] as? Int ?? 0
            let memUsed = (perfStats["In use system memory"] as? Int ?? 0) / (1024 * 1024)
            let memAlloc = (perfStats["Alloc system memory"] as? Int ?? 0) / (1024 * 1024)

            let gen = dict["gpu_gen"] as? Int ?? 0
            let name = (gen > 0 && cores > 0)
                ? "Apple M-series (G\(gen), \(cores) cores)"
                : "GPU"

            result = GPUSnapshot(
                name: name, cores: cores, deviceUtil: device,
                rendererUtil: renderer, tilerUtil: tiler,
                memUsedMB: memUsed, memAllocMB: memAlloc)

            break  // Use first accelerator
        }

        return result
    }

    // MARK: - Disk (URLResourceValues — Apple's documented volume capacity API)

    /// Disk capacity via URLResourceValues. Uses `volumeAvailableCapacityForImportantUsage`,
    /// which is the value Finder shows: it INCLUDES purgeable space (caches, local snapshots,
    /// evictable cloud files) that macOS reclaims on demand. Counting only non-purgeable free
    /// space falsely reports a nearly-full disk — the same "ignore what the OS can reclaim"
    /// mistake as judging memory by used% instead of pressure.
    /// Units are decimal GB (1e9) to match Finder/Apple conventions.
    /// No subprocess: replaces the old `diskutil apfs list` shell-out entirely.
    /// Always measures the startup disk; also the external drive chosen in Settings, if any.
    func collectDisk() -> DiskSnapshot {
        var snap = measureVolume(path: "/")
        snap.name = Self.rootVolumeName()
        extIODriverIDs = []
        let wanted = DiskSelection.selected
        if !wanted.isEmpty {
            if rootIODriverID == nil { rootIODriverID = Self.blockDriverID(forPath: "/") }
            let mounted = DiskSelection.availableVolumes()
            for choice in wanted {
                if let vol = mounted.first(where: { $0.uuid == choice.uuid }) {
                    if let id = Self.blockDriverID(forPath: vol.path) { extIODriverIDs.insert(id) }
                    let m = measureVolume(path: vol.path)
                    snap.externals.append(ExternalDisk(name: vol.name, mounted: true,
                                                       totalGB: m.totalGB, usedGB: m.usedGB, freeGB: m.freeGB))
                } else {
                    snap.externals.append(ExternalDisk(
                        name: choice.name.isEmpty ? "External" : choice.name, mounted: false))
                }
            }
        }
        return snap
    }

    /// The physical drive a mounted volume lives on: the volume's BSD device (statfs),
    /// then up the IOService plane to its IOBlockStorageDriver. Works through APFS
    /// (volume → container → synthesized disk → physical partition → whole disk).
    static func blockDriverID(forPath path: String) -> UInt64? {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return nil }
        let from = withUnsafePointer(to: &fs.f_mntfromname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        guard from.hasPrefix("/dev/") else { return nil }
        let bsd = String(from.dropFirst(5))
        guard let match = IOBSDNameMatching(kIOMainPortDefault, 0, bsd) else { return nil }
        var entry = IOServiceGetMatchingService(kIOMainPortDefault, match)
        guard entry != 0 else { return nil }
        for _ in 0..<24 {
            if IOObjectConformsTo(entry, "IOBlockStorageDriver") != 0 {
                var id: UInt64 = 0
                IORegistryEntryGetRegistryEntryID(entry, &id)
                IOObjectRelease(entry)
                return id
            }
            var parent: io_registry_entry_t = 0
            let kr = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
            IOObjectRelease(entry)
            guard kr == KERN_SUCCESS, parent != 0 else { return nil }
            entry = parent
        }
        IOObjectRelease(entry)
        return nil
    }

    private static func rootVolumeName() -> String {
        let url = URL(fileURLWithPath: "/")
        return (try? url.resourceValues(forKeys: [.volumeLocalizedNameKey]))?
            .volumeLocalizedName ?? "Storage"
    }

    private func measureVolume(path: String) -> DiskSnapshot {
        let url = URL(fileURLWithPath: path)
        let keys: Set<URLResourceKey> = [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ]
        if let v = try? url.resourceValues(forKeys: keys),
           let total = v.volumeTotalCapacity, total > 0 {
            // Important-usage includes purgeable space; some file systems (exFAT, FAT)
            // report 0 or nothing for it, so fall back to the plain available capacity.
            let important = v.volumeAvailableCapacityForImportantUsage ?? 0
            let free = important > 0 ? Int64(important) : Int64(v.volumeAvailableCapacity ?? 0)
            let totalGB = Double(total) / 1e9
            let freeGB = Double(free) / 1e9
            return DiskSnapshot(totalGB: totalGB,
                                usedGB: max(totalGB - freeGB, 0),
                                freeGB: freeGB)
        }

        // Fallback: statvfs (excludes purgeable, so it under-reports free space)
        var stat = statvfs()
        guard statvfs(path, &stat) == 0 else {
            return DiskSnapshot(totalGB: 0, usedGB: 0, freeGB: 0)
        }
        let total = Double(stat.f_blocks) * Double(stat.f_frsize) / 1e9
        let free = Double(stat.f_bavail) * Double(stat.f_frsize) / 1e9
        return DiskSnapshot(totalGB: total, usedGB: total - free, freeGB: free)
    }

    // MARK: - Battery

    func collectBattery() -> BatterySnapshot {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [Any],
              let first = list.first
        else {
            return BatterySnapshot(percent: 0, isCharging: false, isPresent: false)
        }

        let desc = IOPSGetPowerSourceDescription(info, first as CFTypeRef)?
            .takeUnretainedValue() as? [String: Any] ?? [:]

        let percent = desc[kIOPSCurrentCapacityKey] as? Int ?? 0
        let charging = (desc[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue

        return BatterySnapshot(percent: percent, isCharging: charging, isPresent: true)
    }

    // MARK: - System

    func collectSystem() -> SystemSnapshot {
        // Uptime via sysctl kern.boottime
        var boottime = timeval()
        var size = MemoryLayout<timeval>.size
        sysctlbyname("kern.boottime", &boottime, &size, nil, 0)
        let uptime = Int(Date().timeIntervalSince1970) - Int(boottime.tv_sec)

        // Process count
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var procSize: Int = 0
        sysctl(&mib, 3, nil, &procSize, nil, 0)
        let count = procSize / MemoryLayout<kinfo_proc>.size

        let (selfCPU, share) = measureSelfLoad()
        return SystemSnapshot(uptimeSeconds: uptime, processCount: count,
                              selfCPUPercent: selfCPU, selfShareOfLoad: share,
                              selfFootprintBytes: Self.selfFootprintBytes())
    }

    // MARK: - Self Load (MacTR's own cost)

    /// Measures over a ~2s window so a single 0.5s tick (one render + JPEG encode)
    /// does not make the figure jump. Both sides of the ratio are unit-free fractions,
    /// so no tick-rate assumption is needed:
    ///   self   = own CPU seconds / wall seconds             (cores used by MacTR)
    ///   system = busy ticks / total ticks × logical cores   (cores used by everyone)
    private func measureSelfLoad() -> (Double, Double?) {
        let now = Date()
        var ru = rusage()
        getrusage(RUSAGE_SELF, &ru)
        let cpuSec = Double(ru.ru_utime.tv_sec) + Double(ru.ru_utime.tv_usec) / 1e6
                   + Double(ru.ru_stime.tv_sec) + Double(ru.ru_stime.tv_usec) / 1e6
        let ticks = hostCPUTicks()

        guard let prevWall = prevSelfWall, let ticks else {
            prevSelfWall = now; prevSelfCPUSeconds = cpuSec
            if let ticks { prevHostTicks = ticks }
            return (0, nil)
        }
        let wall = now.timeIntervalSince(prevWall)
        guard wall >= 2.0 else { return (lastSelfCPU, lastSelfShare) }

        let selfCores = max(0, cpuSec - prevSelfCPUSeconds) / wall
        lastSelfCPU = selfCores * 100

        // natural_t counters wrap (~49 days of aggregate ticks on 10 cores);
        // wrapping subtraction per field keeps the delta correct across a wrap.
        let dUser = Double(ticks.0 &- prevHostTicks.0), dSys = Double(ticks.1 &- prevHostTicks.1)
        let dIdle = Double(ticks.2 &- prevHostTicks.2), dNice = Double(ticks.3 &- prevHostTicks.3)
        let dBusy = dUser + dSys + dNice
        let dTotal = dBusy + dIdle
        if dTotal > 0 {
            let ncpu = Double(ProcessInfo.processInfo.activeProcessorCount)
            let systemCores = dBusy / dTotal * ncpu
            lastSelfShare = systemCores > 0.01 ? min(100, selfCores / systemCores * 100) : nil
        } else {
            lastSelfShare = nil
        }

        prevSelfWall = now; prevSelfCPUSeconds = cpuSec; prevHostTicks = ticks
        return (lastSelfCPU, lastSelfShare)
    }

    /// Aggregate host CPU ticks summed over all cores: (user, system, idle, nice).
    private func hostCPUTicks() -> (UInt32, UInt32, UInt32, UInt32)? {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        // cpu_ticks index order: CPU_STATE_USER, CPU_STATE_SYSTEM, CPU_STATE_IDLE, CPU_STATE_NICE
        return (info.cpu_ticks.0, info.cpu_ticks.1, info.cpu_ticks.2, info.cpu_ticks.3)
    }

    /// TASK_VM_INFO phys_footprint — the "Memory" column of Activity Monitor.
    static func selfFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? info.phys_footprint : 0
    }

    // MARK: - Network Traffic (sysctl — no subprocess, 64-bit counters)

    func collectNetwork() -> NetworkSnapshot {
        let now = Date()
        let (totalRx, totalTx) = sysctlNetworkBytes()

        var rxPerSec: Double = 0
        var txPerSec: Double = 0

        if let prevTime = prevNetTime, prevNetRx > 0 {
            let elapsed = now.timeIntervalSince(prevTime)
            if elapsed > 0 {
                let dRx = totalRx > prevNetRx ? totalRx - prevNetRx : 0
                let dTx = totalTx > prevNetTx ? totalTx - prevNetTx : 0
                rxPerSec = Double(dRx) / elapsed
                txPerSec = Double(dTx) / elapsed
            }
        }

        prevNetRx = totalRx
        prevNetTx = totalTx
        prevNetTime = now

        return NetworkSnapshot(rxBytesPerSec: rxPerSec, txBytesPerSec: txPerSec)
    }

    /// Read 64-bit network byte counters via sysctl NET_RT_IFLIST2 (no subprocess).
    private func sysctlNetworkBytes() -> (rx: UInt64, tx: UInt64) {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len: Int = 0
        sysctl(&mib, 6, nil, &len, nil, 0)
        guard len > 0 else { return (0, 0) }

        var buf = [UInt8](repeating: 0, count: len)
        sysctl(&mib, 6, &buf, &len, nil, 0)

        var totalRx: UInt64 = 0
        var totalTx: UInt64 = 0
        var offset = 0

        while offset < len {
            let (msgLen, msgType) = buf.withUnsafeBufferPointer { ptr in
                let p = (ptr.baseAddress! + offset).withMemoryRebound(to: if_msghdr.self, capacity: 1) { $0.pointee }
                return (Int(p.ifm_msglen), Int32(p.ifm_type))
            }
            guard msgLen > 0 else { break }

            if msgType == RTM_IFINFO2 {
                let data = buf.withUnsafeBufferPointer { ptr in
                    (ptr.baseAddress! + offset).withMemoryRebound(to: if_msghdr2.self, capacity: 1) { $0.pointee.ifm_data }
                }
                if data.ifi_type != 24 {  // skip loopback
                    totalRx += data.ifi_ibytes
                    totalTx += data.ifi_obytes
                }
            }

            offset += msgLen
        }
        return (totalRx, totalTx)
    }

    // MARK: - Disk I/O (IOKit disk stats)

    func collectDiskIO() -> DiskIOSnapshot {
        let now = Date()
        var totalRead: UInt64 = 0
        var totalWrite: UInt64 = 0
        var driverBytes: [UInt64: (read: UInt64, write: UInt64)] = [:]

        // Use IOKit to get disk statistics
        let matching = IOServiceMatching("IOBlockStorageDriver")
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS
        else { return DiskIOSnapshot(readBytesPerSec: 0, writeBytesPerSec: 0) }
        defer { IOObjectRelease(iterator) }

        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer { IOObjectRelease(service); service = IOIteratorNext(iterator) }

            var props: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0)
                    == KERN_SUCCESS,
                  let dict = props?.takeRetainedValue() as? [String: Any],
                  let stats = dict["Statistics"] as? [String: Any]
            else { continue }

            let rb = stats["Bytes (Read)"] as? UInt64 ?? 0
            let wb = stats["Bytes (Write)"] as? UInt64 ?? 0
            totalRead += rb
            totalWrite += wb
            if !extIODriverIDs.isEmpty {
                var id: UInt64 = 0
                IORegistryEntryGetRegistryEntryID(service, &id)
                if extIODriverIDs.contains(id) || id == rootIODriverID { driverBytes[id] = (rb, wb) }
            }
        }

        var readPerSec: Double = 0
        var writePerSec: Double = 0

        if let prevTime = prevDiskTime {
            let elapsed = now.timeIntervalSince(prevTime)
            if elapsed > 0 && prevDiskRead > 0 {
                if totalRead >= prevDiskRead {
                    readPerSec = Double(totalRead - prevDiskRead) / elapsed
                }
                if totalWrite >= prevDiskWrite {
                    writePerSec = Double(totalWrite - prevDiskWrite) / elapsed
                }
            }
        }

        // Per-drive split (only while an external disk is selected)
        var split: DiskIOSplit? = nil
        if !extIODriverIDs.isEmpty, let root = rootIODriverID, let prevTime = prevDiskTime {
            let elapsed = now.timeIntervalSince(prevTime)
            func rate(_ id: UInt64) -> (Double, Double) {
                guard elapsed > 0, let cur = driverBytes[id], let old = prevDriverBytes[id],
                      cur.read >= old.read, cur.write >= old.write else { return (0, 0) }
                return (Double(cur.read - old.read) / elapsed, Double(cur.write - old.write) / elapsed)
            }
            let (ir, iw) = rate(root)
            // Ext = all chosen external drives together (the root drive is never counted twice).
            var er = 0.0, ew = 0.0
            for id in extIODriverIDs where id != root {
                let (r, w) = rate(id); er += r; ew += w
            }
            split = DiskIOSplit(internalRead: ir, internalWrite: iw,
                                externalRead: er, externalWrite: ew)
        }
        prevDriverBytes = driverBytes

        prevDiskRead = totalRead
        prevDiskWrite = totalWrite
        prevDiskTime = now

        return DiskIOSnapshot(readBytesPerSec: readPerSec, writeBytesPerSec: writePerSec,
                              perDrive: split)
    }

    // MARK: - Temperature (SMC)

    func collectTemperature() -> TemperatureSnapshot {
        let thermalState = ProcessInfo.processInfo.thermalState.rawValue

        var cpuTemp: Double? = nil
        var gpuTemp: Double? = nil

        // Primary: IOHIDEventSystemClient (works on all Apple Silicon without sudo)
        var hidCpu: Double = -1
        var hidGpu: Double = -1
        readThermalSensors(&hidCpu, &hidGpu)
        if hidCpu > 0 { cpuTemp = hidCpu }
        if hidGpu > 0 { gpuTemp = hidGpu }
        if smcLogOnce {
            log("[Temp] HID: CPU=\(hidCpu > 0 ? String(format: "%.1f°C", hidCpu) : "N/A"), GPU=\(hidGpu > 0 ? String(format: "%.1f°C", hidGpu) : "N/A")")
        }

        // Fallback: SMC keys (for Intel or if HID fails)
        if cpuTemp == nil || gpuTemp == nil {
            if !smcOpened { openSMC() }
        }

        if smcOpened && (cpuTemp == nil || gpuTemp == nil) {
            // Apple Silicon CPU temperature keys (M1/M1 Pro/M2/M3/M4/M5)
            // Try all known keys — first valid reading wins
            let cpuKeys = [
                // M1/M1 Pro/M1 Max
                "Tp09", "Tp0T", "Tp01", "Tp05", "Tp0D", "Tp0H", "Tp0L", "Tp0P",
                // M2/M2 Pro/M2 Max
                "Tp1h", "Tp1t", "Tp1p", "Tp1l", "Tp0X", "Tp0b", "Tp0f", "Tp0j",
                // M3/M3 Pro
                "Te05", "Te0L", "Te0P", "Tf04", "Tf09", "Tf0A", "Tf0D",
                // M4
                "Tp0V", "Tp0Y", "Tp0e",
                // M5
                "Tp00", "Tp04", "Tp08", "Tp0C",
                // Intel fallback
                "Tc0p", "Tc0c",
            ]
            // Average all valid CPU temp readings for accuracy (only if HID failed)
            if cpuTemp == nil {
                var cpuTemps: [(String, Double)] = []
                for key in cpuKeys {
                    if let t = readSMCTemp(key), t > 10 && t < 120 {
                        cpuTemps.append((key, t))
                    }
                }
                if !cpuTemps.isEmpty {
                    cpuTemp = cpuTemps.map(\.1).reduce(0, +) / Double(cpuTemps.count)
                    if smcLogOnce {
                        log("[SMC] CPU temps: \(cpuTemps.map { "\($0.0)=\(String(format: "%.1f", $0.1))°C" }.joined(separator: ", "))")
                    }
                }
            }

            // GPU temperature keys
            let gpuKeys = [
                // M1/M1 Pro
                "Tg05", "Tg0D", "Tg0L", "Tg0T",
                // M2
                "Tg0f", "Tg0j",
                // M3
                "Tf44", "Tf49", "Tf4A", "Tf4D",
                // M4
                "Tg0G", "Tg0H", "Tg1U", "Tg1k", "Tg0K",
                // M5
                "Tg0U", "Tg0X", "Tg0d", "Tg0g",
                // Intel fallback
                "Tg0p", "Tg0d",
            ]
            if gpuTemp == nil {
                var gpuTemps: [(String, Double)] = []
                for key in gpuKeys {
                    if let t = readSMCTemp(key), t > 10 && t < 120 {
                        gpuTemps.append((key, t))
                    }
                }
                if !gpuTemps.isEmpty {
                    gpuTemp = gpuTemps.map(\.1).reduce(0, +) / Double(gpuTemps.count)
                    if smcLogOnce {
                        log("[SMC] GPU temps: \(gpuTemps.map { "\($0.0)=\(String(format: "%.1f", $0.1))°C" }.joined(separator: ", "))")
                    }
                }
            }
            smcLogOnce = false
        }

        return TemperatureSnapshot(cpuTemp: cpuTemp, gpuTemp: gpuTemp, thermalState: thermalState)
    }

    // MARK: - SMC Helpers

    private func openSMC() {
        let matching = IOServiceMatching("AppleSMC")
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS
        else { return }
        defer { IOObjectRelease(iterator) }

        let service = IOIteratorNext(iterator)
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }

        if IOServiceOpen(service, mach_task_self_, 0, &smcConn) == KERN_SUCCESS {
            smcOpened = true
        }
    }

    // SMCKeyData_t matches the Stats app's struct layout (github.com/exelban/stats)
    private struct SMCKeyData_t {
        struct vers_t {
            var major: UInt8 = 0
            var minor: UInt8 = 0
            var build: UInt8 = 0
            var reserved: UInt8 = 0
            var release: UInt16 = 0
        }
        struct LimitData_t {
            var version: UInt16 = 0
            var length: UInt16 = 0
            var cpuPLimit: UInt32 = 0
            var gpuPLimit: UInt32 = 0
            var memPLimit: UInt32 = 0
        }
        struct keyInfo_t {
            var dataSize: UInt32 = 0
            var dataType: UInt32 = 0
            var dataAttributes: UInt8 = 0
        }

        var key: UInt32 = 0
        var vers = vers_t()
        var pLimitData = LimitData_t()
        var keyInfo = keyInfo_t()
        var padding: UInt16 = 0
        var result: UInt8 = 0
        var status: UInt8 = 0
        var data8: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: (UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,
                    UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,
                    UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,
                    UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8) = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
    }

    private func fourCC(_ s: String) -> UInt32 {
        var r: UInt32 = 0
        for c in s.utf8 { r = (r << 8) | UInt32(c) }
        return r
    }

    private func smcCall(_ input: inout SMCKeyData_t, _ output: inout SMCKeyData_t) -> kern_return_t {
        let inputSize = MemoryLayout<SMCKeyData_t>.stride
        var outputSize = MemoryLayout<SMCKeyData_t>.stride
        return IOConnectCallStructMethod(smcConn, 2, &input, inputSize, &output, &outputSize)
    }

    private func readSMCTemp(_ key: String) -> Double? {
        guard smcOpened else { return nil }

        // Step 1: Get key info
        var ki = SMCKeyData_t()
        var ko = SMCKeyData_t()
        ki.key = fourCC(key)
        ki.data8 = 9  // kSMCGetKeyInfo
        guard smcCall(&ki, &ko) == KERN_SUCCESS else { return nil }

        // Step 2: Read value
        var ri = SMCKeyData_t()
        var ro = SMCKeyData_t()
        ri.key = fourCC(key)
        ri.keyInfo.dataSize = ko.keyInfo.dataSize
        ri.data8 = 5  // kSMCReadKey
        guard smcCall(&ri, &ro) == KERN_SUCCESS else { return nil }

        let b = ro.bytes
        let dt = ko.keyInfo.dataType
        let t0 = UInt8((dt >> 24) & 0xFF)
        let t1 = UInt8((dt >> 16) & 0xFF)
        let t2 = UInt8((dt >> 8) & 0xFF)
        let t3 = UInt8(dt & 0xFF)

        // "flt " (0x666C7420) = IEEE float
        if (t0, t1, t2, t3) == (0x66, 0x6C, 0x74, 0x20) {
            let raw = (UInt32(b.0) << 24) | (UInt32(b.1) << 16) | (UInt32(b.2) << 8) | UInt32(b.3)
            return Double(Float(bitPattern: raw))
        }
        // "sp78" = signed 7.8 fixed point (value / 256)
        if (t0, t1, t2, t3) == (0x73, 0x70, 0x37, 0x38) {
            return Double(Int16(bigEndian: Int16(UInt16(b.0) << 8 | UInt16(b.1)))) / 256.0
        }
        // "sp87" = signed 8.7 fixed point (value / 128)
        if (t0, t1, t2, t3) == (0x73, 0x70, 0x38, 0x37) {
            return Double(Int16(bigEndian: Int16(UInt16(b.0) << 8 | UInt16(b.1)))) / 128.0
        }
        // "ui8 "
        if (t0, t1, t2, t3) == (0x75, 0x69, 0x38, 0x20) {
            return Double(b.0)
        }
        return nil
    }
}
