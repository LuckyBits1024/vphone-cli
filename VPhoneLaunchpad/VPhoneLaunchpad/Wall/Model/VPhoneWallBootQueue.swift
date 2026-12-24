import Foundation
import Observation

/// Serializes/throttles concurrent cold boots so starting many VMs at once
/// does not saturate host CPU and APFS I/O.
@Observable
final class VPhoneWallBootQueue {
    typealias Path = VPhoneLaunchpadMachinePath
    typealias BootHandler = @MainActor (Path, @escaping @MainActor (String) -> Void) async -> Bool

    private static let concurrencyKey = "VPhoneLaunchpadWallBootConcurrency"

    var maxConcurrent: Int {
        didSet {
            let clamped = min(4, max(1, maxConcurrent))
            if maxConcurrent != clamped {
                maxConcurrent = clamped
                return
            }
            UserDefaults.standard.set(maxConcurrent, forKey: Self.concurrencyKey)
            pump()
        }
    }

    private(set) var pending: [Path] = []
    private(set) var bootingStages: [Path: String] = [:]

    @ObservationIgnored
    private var inFlightTasks: [Path: Task<Void, Never>] = [:]
    @ObservationIgnored
    private var completionWaiters: [Path: [CheckedContinuation<Bool, Never>]] = [:]
    @ObservationIgnored
    var bootHandler: BootHandler?

    init(maxConcurrent: Int? = nil) {
        let saved = UserDefaults.standard.integer(forKey: Self.concurrencyKey)
        self.maxConcurrent = min(4, max(1, maxConcurrent ?? (saved > 0 ? saved : 2)))
    }

    var activeCount: Int {
        inFlightTasks.count
    }

    var queuedCount: Int {
        pending.count
    }

    var activeOrQueuedPaths: Set<Path> {
        Set(pending).union(inFlightTasks.keys)
    }

    /// 1-based queue position, or nil if not waiting in queue.
    func position(of machine: Path) -> Int? {
        pending.firstIndex(of: machine).map { $0 + 1 }
    }

    func stage(of machine: Path) -> String? {
        bootingStages[machine]
    }

    func isBooting(_ machine: Path) -> Bool {
        inFlightTasks[machine] != nil
    }

    func isTracked(_ machine: Path) -> Bool {
        inFlightTasks[machine] != nil || pending.contains(machine)
    }

    /// Enqueues machines that are not already queued or booting.
    func enqueue(_ machines: [Path]) {
        for machine in machines where !isTracked(machine) {
            pending.append(machine)
        }
        pump()
    }

    /// Enqueues one machine and awaits its boot completion (true = ready, false = failed/cancelled).
    func enqueueAndWait(_ machine: Path) async -> Bool {
        if !isTracked(machine) {
            pending.append(machine)
        }
        return await withCheckedContinuation { continuation in
            completionWaiters[machine, default: []].append(continuation)
            pump()
        }
    }

    func cancel(_ machine: Path) {
        if let idx = pending.firstIndex(of: machine) {
            pending.remove(at: idx)
            resolveWaiters(for: machine, succeeded: false)
            return
        }
        if let task = inFlightTasks[machine] {
            task.cancel()
        }
    }

    func cancelAll() {
        let queued = pending
        pending.removeAll()
        for machine in queued {
            resolveWaiters(for: machine, succeeded: false)
        }
        for task in inFlightTasks.values {
            task.cancel()
        }
    }

    // MARK: - Scheduling

    private func pump() {
        guard let handler = bootHandler else { return }
        while inFlightTasks.count < maxConcurrent, !pending.isEmpty {
            let machine = pending.removeFirst()
            bootingStages[machine] = String(localized: "Starting…")
            let task = Task { @MainActor [weak self] in
                let ok = await handler(machine) { [weak self] stage in
                    self?.bootingStages[machine] = stage
                }
                guard let self else { return }
                self.inFlightTasks.removeValue(forKey: machine)
                self.bootingStages.removeValue(forKey: machine)
                self.resolveWaiters(for: machine, succeeded: ok)
                self.pump()
            }
            inFlightTasks[machine] = task
        }
    }

    private func resolveWaiters(for machine: Path, succeeded: Bool) {
        let waiters = completionWaiters.removeValue(forKey: machine) ?? []
        for waiter in waiters {
            waiter.resume(returning: succeeded)
        }
    }
}
