import Darwin
import Foundation
import Observation

/// Collects lightweight host macOS CPU %, VM process CPU %, RAM usage, and
/// allocated VM disk capacity metrics for the RicoRunner-style bottom-left
/// sidebar telemetry panel.
@Observable
final class VPhoneWallSystemMetrics {
    struct Snapshot: Equatable, Sendable {
        var hostCPUPercent: Double = 0
        var vmCPUPercent: Double = 0
        var wallCPUPercent: Double = 0
        var otherVMCPUPercent: Double = 0
        var hostUsedMemoryGB: Double = 0
        var hostTotalMemoryGB: Double = 0
        var vmDiskGB: Double = 0
        var hostFreeDiskGB: Double = 0
        var hostTotalDiskGB: Double = 0
    }

    private(set) var snapshot = Snapshot()

    @ObservationIgnored
    private var prevCPUTicks: (user: UInt64, sys: UInt64, idle: UInt64, nice: UInt64)?
    @ObservationIgnored
    private var prevProcSamples: [pid_t: UInt64] = [:]
    @ObservationIgnored
    private var prevProcSampleTime: UInt64 = 0

    init() {
        snapshot.hostTotalMemoryGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
        refresh(machines: [], wallPIDs: [], otherVMPIDs: [])
    }

    func refresh(
        machines: [VPhoneLaunchpadMachine],
        wallPIDs: Set<pid_t> = [],
        otherVMPIDs: Set<pid_t> = [],
    ) {
        let totalMemGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
        let usedMemGB = Self.readHostUsedMemoryGB()
        let hostCPU = readHostCPUPercent()
        let (wallCPU, otherCPU) = readVMCPUPercents(wallPIDs: wallPIDs, otherPIDs: otherVMPIDs)
        let (freeDiskGB, totalDiskGB) = Self.readVolumeDiskGB()
        let vmDiskBytes = Self.measureVMDiskBytes(machines: machines)

        snapshot = Snapshot(
            hostCPUPercent: hostCPU,
            vmCPUPercent: min(100, wallCPU + otherCPU),
            wallCPUPercent: min(100, wallCPU),
            otherVMCPUPercent: min(100, otherCPU),
            hostUsedMemoryGB: usedMemGB,
            hostTotalMemoryGB: totalMemGB,
            vmDiskGB: Double(vmDiskBytes) / 1_000_000_000.0,
            hostFreeDiskGB: freeDiskGB,
            hostTotalDiskGB: totalDiskGB,
        )
    }

    private func readHostCPUPercent() -> Double {
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        var info = host_cpu_load_info_data_t()
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return snapshot.hostCPUPercent }
        let cur = (
            user: UInt64(info.cpu_ticks.0),
            sys: UInt64(info.cpu_ticks.1),
            idle: UInt64(info.cpu_ticks.2),
            nice: UInt64(info.cpu_ticks.3),
        )
        defer { prevCPUTicks = cur }
        guard let prev = prevCPUTicks else { return snapshot.hostCPUPercent }
        let dUser = cur.user >= prev.user ? cur.user - prev.user : 0
        let dSys = cur.sys >= prev.sys ? cur.sys - prev.sys : 0
        let dIdle = cur.idle >= prev.idle ? cur.idle - prev.idle : 0
        let dNice = cur.nice >= prev.nice ? cur.nice - prev.nice : 0
        let total = dUser + dSys + dIdle + dNice
        guard total > 0 else { return 0 }
        return min(100, Double(dUser + dSys + dNice) * 100.0 / Double(total))
    }

    private func readVMCPUPercents(wallPIDs: Set<pid_t>, otherPIDs: Set<pid_t>) -> (wall: Double, other: Double) {
        let allPIDs = wallPIDs.union(otherPIDs).filter { $0 > 0 }
        let now = DispatchTime.now().uptimeNanoseconds
        guard !allPIDs.isEmpty else {
            prevProcSamples = [:]
            prevProcSampleTime = now
            return (0, 0)
        }

        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let numer = UInt64(max(1, timebase.numer))
        let denom = UInt64(max(1, timebase.denom))

        var current: [pid_t: UInt64] = [:]
        for pid in allPIDs {
            var info = proc_taskinfo()
            let expected = Int32(MemoryLayout<proc_taskinfo>.size)
            let got = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, expected)
            guard got == expected else { continue }
            let rawTime = info.pti_total_user &+ info.pti_total_system
            let ns = (rawTime / denom) &* numer + ((rawTime % denom) &* numer) / denom
            current[pid] = ns
        }

        defer {
            prevProcSamples = current
            prevProcSampleTime = now
        }

        guard prevProcSampleTime > 0, now > prevProcSampleTime else {
            return (snapshot.wallCPUPercent, snapshot.otherVMCPUPercent)
        }
        let elapsedNS = Double(now - prevProcSampleTime)
        let logicalCPUs = Double(max(1, ProcessInfo.processInfo.activeProcessorCount))
        let capacityNS = elapsedNS * logicalCPUs
        guard capacityNS > 0 else { return (0, 0) }

        var wallDelta: UInt64 = 0
        var otherDelta: UInt64 = 0
        for (pid, curNS) in current {
            guard let prevNS = prevProcSamples[pid], curNS >= prevNS else { continue }
            let delta = curNS - prevNS
            if wallPIDs.contains(pid) {
                wallDelta &+= delta
            } else {
                otherDelta &+= delta
            }
        }
        let wallPct = min(100, Double(wallDelta) * 100.0 / capacityNS)
        let otherPct = min(100, Double(otherDelta) * 100.0 / capacityNS)
        return (wallPct, otherPct)
    }

    private nonisolated static func readHostUsedMemoryGB() -> Double {
        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        var stats = vm_statistics64_data_t()
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let usedPages = UInt64(stats.active_count)
            + UInt64(stats.wire_count)
            + UInt64(stats.compressor_page_count)
        return Double(usedPages * UInt64(pageSize)) / 1_073_741_824.0
    }

    private nonisolated static func readVolumeDiskGB() -> (freeGB: Double, totalGB: Double) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let values = try? home.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeTotalCapacityKey,
        ])
        let free = Double(values?.volumeAvailableCapacityForImportantUsage ?? 0) / 1_000_000_000.0
        let total = Double(values?.volumeTotalCapacity ?? 0) / 1_000_000_000.0
        return (free, total)
    }

    /// Sums physically allocated blocks (`st_blocks * 512`) inside each
    /// machine's top-level directory so sparse APFS `Disk.img` reflects true
    /// disk footprint instead of nominal capacity.
    private nonisolated static func measureVMDiskBytes(machines: [VPhoneLaunchpadMachine]) -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        for machine in machines {
            guard let items = try? fm.contentsOfDirectory(
                at: machine.path.url,
                includingPropertiesForKeys: nil,
                options: [.skipsSubdirectoryDescendants],
            ) else {
                let disk = machine.path.url.appendingPathComponent("Disk.img").path
                var st = stat()
                if stat(disk, &st) == 0 {
                    total += Int64(st.st_blocks) * 512
                }
                continue
            }
            for item in items {
                var st = stat()
                if lstat(item.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG {
                    total += Int64(st.st_blocks) * 512
                }
            }
        }
        return total
    }
}
