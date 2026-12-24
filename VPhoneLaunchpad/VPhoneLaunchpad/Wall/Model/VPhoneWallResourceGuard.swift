import Foundation
import Observation

/// Tracks host physical memory budget and estimates per-VM memory footprint
/// (accounting for VirtIO memory balloon telemetry or `--memory-min`) to warn
/// or block before launching too many VMs simultaneously.
@Observable
final class VPhoneWallResourceGuard {
    typealias Path = VPhoneLaunchpadMachinePath

    nonisolated static let hostOverheadPerVMMB = 400
    nonisolated static let minimumReservedHostMB = 4096
    private static let reservedKey = "VPhoneLaunchpadWallReservedHostMB"
    private static let warnRatio = 0.80

    let hostTotalMB: Int

    var reservedHostMB: Int {
        didSet {
            let clamped = Self.clampReserved(reservedHostMB, hostTotalMB: hostTotalMB)
            if reservedHostMB != clamped {
                reservedHostMB = clamped
                return
            }
            UserDefaults.standard.set(reservedHostMB, forKey: Self.reservedKey)
        }
    }

    var budgetMB: Int {
        max(0, hostTotalMB - reservedHostMB)
    }

    init(hostTotalMB: Int? = nil) {
        let total = hostTotalMB ?? Int(ProcessInfo.processInfo.physicalMemory >> 20)
        self.hostTotalMB = max(1024, total)
        let saved = UserDefaults.standard.integer(forKey: Self.reservedKey)
        let defaultReserved = max(6144, self.hostTotalMB / 8)
        reservedHostMB = Self.clampReserved(saved > 0 ? saved : defaultReserved, hostTotalMB: self.hostTotalMB)
    }

    private static func clampReserved(_ value: Int, hostTotalMB: Int) -> Int {
        let upper = max(minimumReservedHostMB, hostTotalMB - 2048)
        return min(upper, max(minimumReservedHostMB, value))
    }

    /// Estimates host physical RAM usage in MiB for a single machine.
    nonisolated static func estimatedFootprintMB(
        for machine: VPhoneLaunchpadMachine,
        telemetry: VPhoneWallTelemetry?,
        configuredMemoryMinMB: Int? = nil,
        supportsBalloon: Bool? = nil,
    ) -> Int {
        if let current = telemetry?.currentMemoryMB, current > 0 {
            return current + hostOverheadPerVMMB
        }
        let balloonReady = supportsBalloon ?? Self.bundleSupportsPatchedBalloon(at: machine.path.url)
        let minMB = configuredMemoryMinMB ?? Self.readMemoryMinMB(at: machine.path.url)
        if balloonReady, let minMB, minMB > 0, minMB < machine.memoryMB {
            return minMB + hostOverheadPerVMMB
        }
        return machine.memoryMB + hostOverheadPerVMMB
    }

    /// Current committed memory across all running and queued/booting machines.
    func committedMB(
        machines: [VPhoneLaunchpadMachine],
        activePaths: Set<Path>,
        telemetry: [Path: VPhoneWallTelemetry],
    ) -> Int {
        let byPath = Dictionary(uniqueKeysWithValues: machines.map { ($0.path, $0) })
        var total = 0
        for path in activePaths {
            if let machine = byPath[path] {
                total += Self.estimatedFootprintMB(for: machine, telemetry: telemetry[path])
            }
        }
        return total
    }

    /// Evaluates whether starting `adding` fits within the host memory budget.
    func evaluateStart(
        adding: [Path],
        machines: [VPhoneLaunchpadMachine],
        activePaths: Set<Path>,
        telemetry: [Path: VPhoneWallTelemetry],
    ) -> VPhoneWallGuardDecision {
        let byPath = Dictionary(uniqueKeysWithValues: machines.map { ($0.path, $0) })
        let combined = activePaths.union(adding)
        var projected = 0
        var consumers: [VPhoneWallMemoryConsumer] = []
        for path in combined {
            guard let machine = byPath[path] else { continue }
            let mb = Self.estimatedFootprintMB(for: machine, telemetry: telemetry[path])
            projected += mb
            if activePaths.contains(path) {
                consumers.append(VPhoneWallMemoryConsumer(machine: path, memoryMB: mb))
            }
        }
        consumers.sort { $0.memoryMB > $1.memoryMB }
        let limit = budgetMB
        if projected > limit {
            return .block(projectedMB: projected, budgetMB: limit, topConsumers: Array(consumers.prefix(5)))
        }
        if limit > 0, Double(projected) > Double(limit) * Self.warnRatio {
            return .warn(projectedMB: projected, budgetMB: limit)
        }
        return .allow(projectedMB: projected, budgetMB: limit)
    }

    // MARK: - Machine Config Inspection

    nonisolated static func readMemoryMinMB(at machineURL: URL) -> Int? {
        let configURL = machineURL.appendingPathComponent("config.plist")
        guard let data = try? Data(contentsOf: configURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        if let value = plist["memoryMinMB"] as? Int, value > 0 {
            return value
        }
        if let value = plist["memory_min_mb"] as? Int, value > 0 {
            return value
        }
        return nil
    }

    nonisolated static func bundleSupportsPatchedBalloon(at machineURL: URL) -> Bool {
        let receiptURL = machineURL.appendingPathComponent("PatchReceipt.plist")
        guard let data = try? Data(contentsOf: receiptURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let parts = plist["Parts"] as? [String: Any],
              let kernel = parts["kernelcache"] as? [String: Any],
              let patches = kernel["Patches"] as? [String]
        else { return false }
        return patches.contains("kernel-cfw-virtio_balloon")
    }
}
