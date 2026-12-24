import Foundation
import Observation

/// Manages multi-device group control selection and synchronized input fan-out.
@Observable
final class VPhoneWallSyncController {
    typealias Path = VPhoneLaunchpadMachinePath

    var isSyncEnabled = false
    var selectedTargets: Set<Path> = []
    var activeLeader: Path?
    private(set) var ripples: [Path: VPhoneWallSyncRipple] = [:]

    func isSelected(_ machine: Path) -> Bool {
        selectedTargets.contains(machine)
    }

    func toggleSelection(_ machine: Path) {
        if selectedTargets.contains(machine) {
            selectedTargets.remove(machine)
        } else {
            selectedTargets.insert(machine)
        }
    }

    func setSelected(_ selected: Bool, for machine: Path) {
        if selected {
            selectedTargets.insert(machine)
        } else {
            selectedTargets.remove(machine)
        }
    }

    func selectAll(_ machines: [Path]) {
        selectedTargets = Set(machines)
    }

    func clearSelection() {
        selectedTargets.removeAll()
    }

    /// Removes machines that no longer exist in the library.
    func prune(valid: Set<Path>) {
        selectedTargets = selectedTargets.intersection(valid)
        if let leader = activeLeader, !valid.contains(leader) {
            activeLeader = nil
        }
    }

    /// Returns the list of machines that should receive an input event originating
    /// from `origin`. When sync is enabled and `origin` is in `selectedTargets`,
    /// broadcasts to all eligible selected machines; otherwise targets `origin` alone.
    func resolvedTargets(
        origin: Path,
        eligibleRunning: Set<Path>,
    ) -> [Path] {
        guard isSyncEnabled, selectedTargets.contains(origin) else {
            return eligibleRunning.contains(origin) ? [origin] : []
        }
        let targets = selectedTargets.intersection(eligibleRunning)
        if targets.isEmpty {
            return eligibleRunning.contains(origin) ? [origin] : []
        }
        return targets.sorted { ($0.libraryRoot, $0.name) < ($1.libraryRoot, $1.name) }
    }

    /// Triggers a short visual ripple on follower cards to indicate synchronized input.
    func flashRipples(on targets: [Path], excluding leader: Path, at point: VPhoneWallNormalizedPoint) {
        for target in targets where target != leader {
            let ripple = VPhoneWallSyncRipple(id: UUID(), point: point)
            ripples[target] = ripple
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(260))
                if self?.ripples[target]?.id == ripple.id {
                    self?.ripples.removeValue(forKey: target)
                }
            }
        }
    }
}
