import Foundation
import VPhoneExternalAccessKit

// MARK: - Persistent Per-Machine WebSocket Input Channel

/// Maintains low-latency persistent WebSocket input connections (`/v1/events`)
/// for running Device Wall machines, serializing per-channel `down → move → up`
/// ordering, coalescing 60Hz drag moves, passing explicit `normalized: true`
/// and screen-edge bitmasks (`edge`), and fanning out synchronized group events.
final class VPhoneWallInputRouter {
    typealias Path = VPhoneLaunchpadMachinePath

    private final class MachineChannel {
        let endpoint: VPhoneWallEndpoint
        private var socket: VPhoneAPIWebSocket?
        private var drainTask: Task<Void, Never>?
        private var orderedTask: Task<Void, Never>?

        init(endpoint: VPhoneWallEndpoint) {
            self.endpoint = endpoint
        }

        private func ensureConnected() -> VPhoneAPIWebSocket? {
            if let socket {
                return socket
            }
            let client = VPhoneAPIClient(baseURL: endpoint.baseURL, token: endpoint.token)
            let ws: VPhoneAPIWebSocket
            do {
                ws = try client.openWebSocket()
            } catch {
                NSLog("[wall-input] openWebSocket failed for %@ (%@): %@", endpoint.name, endpoint.baseURL.absoluteString, String(describing: error))
                return nil
            }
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

        /// Enqueues one RPC on this machine's FIFO chain so `down → move → up`
        /// events never race out of order across concurrent tasks.
        func enqueue(_ method: String, params: [String: VPhoneJSONValue]) {
            let previous = orderedTask
            orderedTask = Task { @MainActor [weak self] in
                await previous?.value
                await self?.sendNow(method, params: params)
            }
        }

        func sendNow(_ method: String, params: [String: VPhoneJSONValue]) async {
            for attempt in 0 ..< 2 {
                guard let ws = ensureConnected() else { return }
                do {
                    try await ws.send(method, params: params)
                    return
                } catch {
                    closeSocketOnly()
                    if attempt == 1 { return }
                }
            }
        }

        private func closeSocketOnly() {
            drainTask?.cancel()
            drainTask = nil
            if let ws = socket {
                socket = nil
                Task { await ws.close() }
            }
        }

        func close() {
            orderedTask?.cancel()
            orderedTask = nil
            closeSocketOnly()
        }
    }

    private var channels: [Path: MachineChannel] = [:]
    private var activeTouchTargets: [Path] = []
    private var activeTouchEdge: Int = 0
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

    // MARK: - Touch (with Edge Bitmask, 60Hz Move Coalescing & Stick Prevention)

    /// Begins a normalized touch gesture (`0...1` top-left origin).
    /// `edge` uses iOS digitizer `swipeAim` encoding: `1` top, `2` bottom,
    /// `4` right, `8` left, `0` none — required by SpringBoard/UIKit for
    /// Lock Screen unlock, Home indicator swipe-up, and Control Center.
    func beginTouch(at point: VPhoneWallNormalizedPoint, edge: Int = 0, targets: [Path]) {
        endActiveTouchIfNeeded()
        guard !targets.isEmpty else { return }
        activeTouchTargets = targets
        activeTouchEdge = edge
        lastTouchPoint = point
        lastMoveSentNs = DispatchTime.now().uptimeNanoseconds
        broadcast(to: targets, method: "input.touch", params: Self.touchParams(phase: "down", point: point, edge: edge))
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
        let edge = activeTouchEdge
        activeTouchTargets = []
        activeTouchEdge = 0
        lastTouchPoint = nil
        guard !targets.isEmpty else { return }
        broadcast(to: targets, method: "input.touch", params: Self.touchParams(phase: "up", point: point, edge: edge))
    }

    /// Safety guard: called on window resign / pause / view teardown so a guest
    /// never remains stuck with a finger held down.
    func endActiveTouchIfNeeded() {
        guard !activeTouchTargets.isEmpty, let pt = lastTouchPoint else {
            moveFlushTask?.cancel()
            moveFlushTask = nil
            pendingMovePoint = nil
            activeTouchTargets = []
            activeTouchEdge = 0
            return
        }
        endTouch(at: pt)
    }

    private func flushPendingMove() {
        guard let point = pendingMovePoint, !activeTouchTargets.isEmpty else { return }
        pendingMovePoint = nil
        lastMoveSentNs = DispatchTime.now().uptimeNanoseconds
        broadcast(to: activeTouchTargets, method: "input.touch", params: Self.touchParams(phase: "move", point: point, edge: activeTouchEdge))
    }

    private nonisolated static func touchParams(
        phase: String,
        point: VPhoneWallNormalizedPoint,
        edge: Int,
    ) -> [String: VPhoneJSONValue] {
        var params: [String: VPhoneJSONValue] = [
            "phase": .string(phase),
            "x": .number(point.x),
            "y": .number(point.y),
            "normalized": .bool(true),
        ]
        if edge != 0 {
            params["edge"] = .number(Double(edge))
        }
        return params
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
        let tasks = targets.compactMap { target -> (Path, Task<Result<Void, Error>, Never>)? in
            guard let channel = channels[target] else { return nil }
            let task = Task { @MainActor in
                await channel.sendNow("input.touch", params: Self.touchParams(phase: "down", point: point, edge: 0))
                try? await Task.sleep(for: .milliseconds(35))
                await channel.sendNow("input.touch", params: Self.touchParams(phase: "up", point: point, edge: 0))
                return Result<Void, Error>.success(())
            }
            return (target, task)
        }
        var outcomes: [Path: Result<Void, Error>] = [:]
        for (path, task) in tasks {
            outcomes[path] = await task.value
        }
        return outcomes
    }

    /// Sends a normalized smooth swipe (`down` → interpolated `move`s → `up`) to `targets`.
    /// Automatically attaches bottom/top/left/right edge bitmask when starting near a screen edge.
    func sendNormalizedSwipe(
        from: VPhoneWallNormalizedPoint,
        to: VPhoneWallNormalizedPoint,
        durationMs: Int,
        targets: [Path],
    ) async -> [Path: Result<Void, Error>] {
        let clampedMs = max(60, min(5000, durationMs))
        let steps = max(4, min(30, clampedMs / 20))
        let stepMs = clampedMs / steps
        let edge: Int = if from.y >= 0.92 {
            2
        } else if from.y <= 0.08 {
            1
        } else if from.x <= 0.06 {
            8
        } else if from.x >= 0.94 {
            4
        } else {
            0
        }

        let tasks = targets.compactMap { target -> (Path, Task<Result<Void, Error>, Never>)? in
            guard let channel = channels[target] else { return nil }
            let task = Task { @MainActor in
                await channel.sendNow("input.touch", params: Self.touchParams(phase: "down", point: from, edge: edge))
                for idx in 1 ..< steps {
                    try? await Task.sleep(for: .milliseconds(stepMs))
                    let t = Double(idx) / Double(steps)
                    let pt = VPhoneWallNormalizedPoint(
                        x: from.x + (to.x - from.x) * t,
                        y: from.y + (to.y - from.y) * t,
                    )
                    await channel.sendNow("input.touch", params: Self.touchParams(phase: "move", point: pt, edge: edge))
                }
                try? await Task.sleep(for: .milliseconds(stepMs))
                await channel.sendNow("input.touch", params: Self.touchParams(phase: "up", point: to, edge: edge))
                return Result<Void, Error>.success(())
            }
            return (target, task)
        }
        var outcomes: [Path: Result<Void, Error>] = [:]
        for (path, task) in tasks {
            outcomes[path] = await task.value
        }
        return outcomes
    }

    // MARK: - Parallel Broadcast

    private func broadcast(to targets: [Path], method: String, params: [String: VPhoneJSONValue]) {
        for target in targets {
            channels[target]?.enqueue(method, params: params)
        }
    }
}
