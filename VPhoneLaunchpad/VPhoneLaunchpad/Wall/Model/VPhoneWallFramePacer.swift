import AppKit
import Foundation
import Observation

/// Dynamically assigns display stream profiles (resolution, fps, bitrate)
/// per VM based on visibility, focus windows, hover, interaction, pause state,
/// and macOS sleep/hide lifecycle.
@Observable
final class VPhoneWallFramePacer {
    typealias Path = VPhoneLaunchpadMachinePath

    private(set) var profiles: [Path: VPhoneWallStreamProfile] = [:]

    var isWallViewActive = false { didSet { recomputeAll() } }
    var isAppHidden = false { didSet { recomputeAll() } }
    var isMainWindowMiniaturized = false { didSet { recomputeAll() } }
    var isScreenAsleep = false { didSet { recomputeAll() } }
    var cardWidthPoints: CGFloat = 240 { didSet { recomputeAll() } }
    var idleFPS: Int = 12 { didSet { recomputeAll() } }

    private var visibleCards: Set<Path> = []
    private var hoveredMachine: Path?
    private var interactingMachines: Set<Path> = []
    private var focusedWindows: Set<Path> = []
    private var pausedMachines: Set<Path> = []
    private var trackedMachines: Set<Path> = []
    private var listeners: [Path: [(UUID, (VPhoneWallStreamProfile) -> Void)]] = [:]

    @ObservationIgnored
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init() {
        installSystemObservers()
    }

    deinit {
        let center = NotificationCenter.default
        let wsCenter = NSWorkspace.shared.notificationCenter
        for token in observers {
            center.removeObserver(token)
            wsCenter.removeObserver(token)
        }
    }

    // MARK: - Registration

    func setTrackedMachines(_ machines: Set<Path>) {
        trackedMachines = machines
        for key in Array(profiles.keys) where !machines.contains(key) {
            profiles.removeValue(forKey: key)
        }
        recomputeAll()
    }

    func setVisibleCards(_ visible: Set<Path>) {
        guard visibleCards != visible else { return }
        visibleCards = visible
        recomputeAll()
    }

    func setHovered(_ machine: Path?) {
        guard hoveredMachine != machine else { return }
        hoveredMachine = machine
        recomputeAll()
    }

    func setInteracting(_ machines: Set<Path>) {
        guard interactingMachines != machines else { return }
        interactingMachines = machines
        recomputeAll()
    }

    func setFocusWindowOpen(_ open: Bool, for machine: Path) {
        if open {
            focusedWindows.insert(machine)
        } else {
            focusedWindows.remove(machine)
        }
        recompute(machine)
    }

    func setPausedMachines(_ paused: Set<Path>) {
        guard pausedMachines != paused else { return }
        pausedMachines = paused
        recomputeAll()
    }

    func profile(for machine: Path) -> VPhoneWallStreamProfile {
        profiles[machine] ?? computeProfile(for: machine)
    }

    /// Subscribes to profile changes for `machine` and immediately invokes `handler`.
    /// Returns a cancellation closure.
    @discardableResult
    func observeProfile(
        for machine: Path,
        _ handler: @escaping (VPhoneWallStreamProfile) -> Void,
    ) -> () -> Void {
        let token = UUID()
        listeners[machine, default: []].append((token, handler))
        handler(profile(for: machine))
        return { [weak self] in
            self?.listeners[machine]?.removeAll { $0.0 == token }
        }
    }

    // MARK: - Profile Calculation

    func computeProfile(for machine: Path) -> VPhoneWallStreamProfile {
        if isScreenAsleep || isAppHidden || pausedMachines.contains(machine) {
            return .suspended
        }
        if focusedWindows.contains(machine) {
            return .focused
        }
        guard isWallViewActive, !isMainWindowMiniaturized else {
            return .suspended
        }
        if interactingMachines.contains(machine) {
            return .focused
        }
        if hoveredMachine == machine {
            return .active
        }
        if visibleCards.contains(machine) {
            return .visibleIdle(cardWidthPoints: cardWidthPoints, idleFPS: idleFPS)
        }
        return .suspended
    }

    private func recomputeAll() {
        let all = trackedMachines.union(visibleCards).union(focusedWindows).union(listeners.keys)
        for machine in all {
            recompute(machine)
        }
    }

    private func recompute(_ machine: Path) {
        let next = computeProfile(for: machine)
        let previous = profiles[machine]
        guard previous != next else { return }
        profiles[machine] = next
        if let handlers = listeners[machine] {
            for (_, handler) in handlers {
                handler(next)
            }
        }
    }

    // MARK: - System Notifications

    private func installSystemObservers() {
        let ws = NSWorkspace.shared.notificationCenter
        let app = NotificationCenter.default
        observers.append(ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.isScreenAsleep = true }
        })
        observers.append(ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.isScreenAsleep = false }
        })
        observers.append(app.addObserver(forName: NSApplication.didHideNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.isAppHidden = true }
        })
        observers.append(app.addObserver(forName: NSApplication.didUnhideNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.isAppHidden = false }
        })
    }
}
