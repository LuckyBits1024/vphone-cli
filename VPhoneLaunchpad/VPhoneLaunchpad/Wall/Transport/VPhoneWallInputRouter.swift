import Foundation
import VPhoneExternalAccessKit

// MARK: - Persistent Per-Machine WebSocket Input Channel

/// Maintains low-latency persistent WebSocket input connections (`/v1/events`)
/// for running Device Wall machines, coalescing 60Hz drag moves and fanning out
/// synchronized group-control events in parallel.
final class VPhoneWallInputRouter {
    typealias Path = VPhoneLaunchpadMachinePath

    private final class MachineChannel {
        let endpoint: VPhoneWallEndpoint
        private var socket: VPhoneAPIWebSocket?
        private var drainTask: Task<Void, Never>?
        var supportsScroll = true

        init(endpoint: VPhoneWallEndpoint) {
            self.endpoint = endpoint
        }

        func ensureConnected() -> VPhoneAPIWebSocket? {
            if let socket {
                return socket
            }
            let client = VPhoneAPIClient(baseURL: endpoint.baseURL, token: endpoint.token)
            guard let ws = try? client.openWebSocket() else { return nil }
            socket = ws
            drainTask = Task.detached { [weak self, ws] in
                while !Task.isCancelled {
                    do {
                        _ = try await ws.next()
                    } catch {
                        await MainActor.run {
                            if self?.socket === ws {
                                self?.socket = nil
                            }
                        }
                        break
                    }
                }
            }
            return ws
        }

        func send(_ method: String, params: [String: VPhoneJSONValue]) async {
            guard let ws = ensureConnected() else { return }
            do {
                try await ws.send(method, params: params)
            } catch {
                close()
            }
        }

        func close() {
            drainTask?.cancel()
            drainTask = nil
            if let ws = socket {
                socket = nil
                Task { await ws.close() }
            }
        }
    }

    private var channels: [Path: MachineChannel] = [:]
    private var activeTouchTargets: [Path] = []
    private var lastTouchPoint: VPhoneWallNormalizedPoint?
    private var pendingMovePoint: VPhoneWallNormalizedPoint?
    private var moveFlushTask: Task<Void, Never>?
    private var lastMoveSentNs: UInt64 = 0

    // MARK: - Lifecycle

    func register(endpoint: VPhoneWallEndpoint) {
        let path = endpoint.machinePath
        if let existing = channels[path], existing.endpoint == endpoint {
            return
        }
        channels[path]?.close()
        channels[path] = MachineChannel(endpoint: endpoint)
    }

    func remove(_ machine: Path) {
        channels[machine]?.close()
        channels.removeValue(forKey: machine)
    }

    func closeAll() {
        endActiveTouchIfNeeded()
        for channel in channels.values {
            channel.close()
        }
        channels.removeAll()
    }

    func hasChannel(for machine: Path) -> Bool {
        channels[machine] != nil
    }

    // MARK: - Touch (with 60Hz Move Coalescing & Stick Prevention)

    func beginTouch(at point: VPhoneWallNormalizedPoint, targets: [Path]) {
        endActiveTouchIfNeeded()
        guard !targets.isEmpty else { return }
        activeTouchTargets = targets
        lastTouchPoint = point
        lastMoveSentNs = DispatchTime.now().uptimeNanoseconds
        broadcast(to: targets, method: "input.touch", params: [
            "phase": .string("down"),
            "x": .number(point.x),
            "y": .number(point.y),
        ])
    }

    func moveTouch(to point: VPhoneWallNormalizedPoint) {
        guard !activeTouchTargets.isEmpty else { return }
        lastTouchPoint = point
        pendingMovePoint = point
        let now = DispatchTime.now().uptimeNanoseconds
        let intervalNs: UInt64 = 16_000_000 // ~60 Hz
        if now >= lastMoveSentNs + intervalNs {
            flushPendingMove()
            return
        }
        guard moveFlushTask == nil else { return }
        let delay = (lastMoveSentNs + intervalNs) - now
        moveFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            self?.moveFlushTask = nil
            self?.flushPendingMove()
        }
    }

    func endTouch(at point: VPhoneWallNormalizedPoint) {
        moveFlushTask?.cancel()
        moveFlushTask = nil
        pendingMovePoint = nil
        let targets = activeTouchTargets
        activeTouchTargets = []
        lastTouchPoint = nil
        guard !targets.isEmpty else { return }
        broadcast(to: targets, method: "input.touch", params: [
            "phase": .string("up"),
            "x": .number(point.x),
            "y": .number(point.y),
        ])
    }

    /// Safety guard: called on window resign / pause / view teardown so a guest
    /// never remains stuck with a finger held down.
    func endActiveTouchIfNeeded() {
        guard !activeTouchTargets.isEmpty, let pt = lastTouchPoint else {
            moveFlushTask?.cancel()
            moveFlushTask = nil
            pendingMovePoint = nil
            activeTouchTargets = []
            return
        }
        endTouch(at: pt)
    }

    private func flushPendingMove() {
        guard let point = pendingMovePoint, !activeTouchTargets.isEmpty else { return }
        pendingMovePoint = nil
        lastMoveSentNs = DispatchTime.now().uptimeNanoseconds
        broadcast(to: activeTouchTargets, method: "input.touch", params: [
            "phase": .string("move"),
            "x": .number(point.x),
            "y": .number(point.y),
        ])
    }

    // MARK: - Scroll, Keys, Text, Buttons

    func sendScroll(
        phase: String,
        dx: Double,
        dy: Double,
        at point: VPhoneWallNormalizedPoint,
        targets: [Path],
    ) {
        guard !targets.isEmpty else { return }
        broadcast(to: targets, method: "input.scroll", params: [
            "phase": .string(phase),
            "dx": .number(dx),
            "dy": .number(dy),
            "x": .number(point.x),
            "y": .number(point.y),
        ])
    }

    func sendKey(_ name: String, targets: [Path]) {
        guard !targets.isEmpty else { return }
        broadcast(to: targets, method: "input.key", params: ["name": .string(name)])
    }

    func sendText(_ text: String, targets: [Path]) {
        guard !targets.isEmpty, !text.isEmpty else { return }
        broadcast(to: targets, method: "input.type", params: ["text": .string(text)])
    }

    func sendPaste(_ text: String, targets: [Path]) {
        guard !targets.isEmpty else { return }
        broadcast(to: targets, method: "input.paste", params: ["text": .string(text)])
    }

    func sendButton(_ name: String, targets: [Path]) {
        guard !targets.isEmpty else { return }
        let hardwareKeys: Set<String> = ["home", "power", "volup", "voldown", "side"]
        if hardwareKeys.contains(name) {
            for target in targets {
                guard let channel = channels[target] else { continue }
                let socketPath = channel.endpoint.controlSocketPath
                Task.detached {
                    _ = try? await VPhoneLaunchpadGuestSocket.send(
                        ["t": "key", "name": name, "screen": false],
                        socketPath: socketPath,
                        timeout: 10,
                    )
                }
            }
            return
        }
        broadcast(to: targets, method: "input.button", params: ["name": .string(name)])
    }

    /// Sends a normalized tap (down → brief hold → up) to `targets`.
    func sendNormalizedTap(at point: VPhoneWallNormalizedPoint, targets: [Path]) async -> [Path: Result<Void, Error>] {
        await withTaskGroup(of: (Path, Result<Void, Error>).self) { group in
            for target in targets {
                guard let channel = channels[target] else { continue }
                group.addTask {
                    await channel.send("input.touch", params: [
                        "phase": .string("down"),
                        "x": .number(point.x),
                        "y": .number(point.y),
                    ])
                    try? await Task.sleep(for: .milliseconds(35))
                    await channel.send("input.touch", params: [
                        "phase": .string("up"),
                        "x": .number(point.x),
                        "y": .number(point.y),
                    ])
                    return (target, .success(()))
                }
            }
            var outcomes: [Path: Result<Void, Error>] = [:]
            for await (path, result) in group {
                outcomes[path] = result
            }
            return outcomes
        }
    }

    /// Sends a normalized smooth swipe (`down` → interpolated `move`s → `up`) to `targets`.
    func sendNormalizedSwipe(
        from: VPhoneWallNormalizedPoint,
        to: VPhoneWallNormalizedPoint,
        durationMs: Int,
        targets: [Path],
    ) async -> [Path: Result<Void, Error>] {
        let clampedMs = max(60, min(5000, durationMs))
        let steps = max(4, min(30, clampedMs / 20))
        let stepMs = clampedMs / steps
        return await withTaskGroup(of: (Path, Result<Void, Error>).self) { group in
            for target in targets {
                guard let channel = channels[target] else { continue }
                group.addTask {
                    await channel.send("input.touch", params: [
                        "phase": .string("down"),
                        "x": .number(from.x),
                        "y": .number(from.y),
                    ])
                    for idx in 1 ..< steps {
                        try? await Task.sleep(for: .milliseconds(stepMs))
                        let t = Double(idx) / Double(steps)
                        let nx = from.x + (to.x - from.x) * t
                        let ny = from.y + (to.y - from.y) * t
                        await channel.send("input.touch", params: [
                            "phase": .string("move"),
                            "x": .number(nx),
                            "y": .number(ny),
                        ])
                    }
                    try? await Task.sleep(for: .milliseconds(stepMs))
                    await channel.send("input.touch", params: [
                        "phase": .string("up"),
                        "x": .number(to.x),
                        "y": .number(to.y),
                    ])
                    return (target, .success(()))
                }
            }
            var outcomes: [Path: Result<Void, Error>] = [:]
            for await (path, result) in group {
                outcomes[path] = result
            }
            return outcomes
        }
    }

    // MARK: - Parallel Broadcast

    private func broadcast(to targets: [Path], method: String, params: [String: VPhoneJSONValue]) {
        for target in targets {
            guard let channel = channels[target] else { continue }
            Task { @MainActor in
                await channel.send(method, params: params)
            }
        }
    }
}
