import Foundation
import VPhoneCoreKit
import VPhoneExternalAccessKit

// MARK: - Device Wall Multi-Machine CLI Commands

private nonisolated struct WallActionOutcome: Sendable {
    let path: VPhoneLaunchpadMachinePath
    let ok: Bool
    var error: String?
    var outputPath: String?
    var resultJSON: Data?

    func toDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "name": path.name,
            "libraryRoot": path.libraryRoot,
            "ok": ok,
        ]
        if let error { dict["error"] = error }
        if let outputPath { dict["path"] = outputPath }
        if let resultJSON, let parsed = try? JSONSerialization.jsonObject(with: resultJSON, options: .fragmentsAllowed) {
            dict["result"] = parsed
        }
        return dict
    }
}

extension VPhoneLaunchpadControlCommands {
    private var wall: VPhoneWallSessionStore {
        model.wall
    }

    // MARK: - Target Resolution

    /// Resolves `--targets a,b,c`, `--selected`, or `--all` to concrete machine paths.
    private func resolveWallTargets(
        _ request: VPhoneLaunchpadControlRequest,
        runningOnlyForAll: Bool,
    ) async throws -> [VPhoneLaunchpadMachinePath] {
        if model.machines.machines.isEmpty {
            await model.machines.refresh()
        }
        let rootFilter = request.option("root").map {
            VPhoneMachineConsoleLog.canonical(URL(fileURLWithPath: $0, isDirectory: true))
        }
        let allMachines = model.machines.machines.map(\.path).filter {
            rootFilter == nil || $0.libraryRoot == rootFilter
        }

        if let rawTargets = request.option("targets") {
            let names = rawTargets
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !names.isEmpty else {
                throw VPhoneLaunchpadError("--targets must list at least one machine name.")
            }
            var resolved: [VPhoneLaunchpadMachinePath] = []
            for name in names {
                let matches = allMachines.filter { $0.name == name }
                guard let first = matches.first else {
                    throw VPhoneLaunchpadError("No machine named \(name) was found.")
                }
                guard matches.count == 1 else {
                    throw VPhoneLaunchpadError("\(name) exists in more than one library. Pass --root.")
                }
                if !resolved.contains(first) {
                    resolved.append(first)
                }
            }
            return resolved
        }

        if request.flag("selected") {
            let selected = allMachines.filter { wall.sync.isSelected($0) }
            guard !selected.isEmpty else {
                throw VPhoneLaunchpadError("No machines are currently selected in the Device Wall.")
            }
            return selected
        }

        if request.flag("all") {
            let filtered = runningOnlyForAll
                ? allMachines.filter { model.machines.state(of: $0) == .running }
                : allMachines
            guard !filtered.isEmpty else {
                throw VPhoneLaunchpadError(runningOnlyForAll ? "No running machines were found." : "No machines were found.")
            }
            return filtered
        }

        throw VPhoneLaunchpadError("Specify target machines with --targets <a,b>, --selected, or --all.")
    }

    private func batchEnvelope(
        command: String,
        results: [[String: Any]],
    ) -> [String: Any] {
        let succeeded = results.count { ($0["ok"] as? Bool) == true }
        let failed = results.count - succeeded
        return [
            "command": command,
            "total": results.count,
            "succeeded": succeeded,
            "failed": failed,
            "results": results,
        ]
    }

    private func orderedEnvelope(
        command: String,
        outcomes: [WallActionOutcome],
        order: [VPhoneLaunchpadMachinePath],
    ) -> [String: Any] {
        let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
        let sorted = outcomes.sorted { (rank[$0.path] ?? Int.max) < (rank[$1.path] ?? Int.max) }
        return batchEnvelope(command: command, results: sorted.map { $0.toDictionary() })
    }

    // MARK: - wall status

    func wallStatus() async -> [String: Any] {
        await model.machines.refresh()
        await wall.refreshTelemetry()
        let machines: [[String: Any]] = model.machines.machines.map { machine in
            let path = machine.path
            let phase = wall.phase(of: path)
            let phaseText: String
            var endpointDict: Any = NSNull()
            switch phase {
            case .stopped: phaseText = "stopped"
            case let .queued(pos): phaseText = "queued:#\(pos)"
            case let .booting(stage): phaseText = "booting:\(stage)"
            case let .running(mode):
                switch mode {
                case let .wall(ep):
                    phaseText = "running:wall"
                    endpointDict = [
                        "baseURL": ep.baseURL.absoluteString,
                        "pid": ep.pid,
                        "controlSocket": ep.controlSocketPath,
                    ]
                case .externalWindow:
                    phaseText = "running:external"
                }
            case .paused: phaseText = "paused"
            case .panicked: phaseText = "panicked"
            }
            let tel = wall.telemetry[path]
            return [
                "name": machine.name,
                "libraryRoot": machine.libraryRoot,
                "phase": phaseText,
                "selected": wall.sync.isSelected(path),
                "memoryMB": machine.memoryMB,
                "currentMemoryMB": tel?.currentMemoryMB ?? NSNull(),
                "minMemoryMB": tel?.minMemoryMB ?? NSNull(),
                "fps": tel?.currentFPS ?? 0,
                "transport": tel?.transport.rawValue ?? "none",
                "endpoint": endpointDict,
                "bootError": wall.bootErrors[path] ?? NSNull(),
            ]
        }
        return [
            "viewMode": wall.viewMode.rawValue,
            "syncEnabled": wall.sync.isSyncEnabled,
            "hostMemoryTotalMB": wall.resourceGuard.hostTotalMB,
            "hostMemoryReservedMB": wall.resourceGuard.reservedHostMB,
            "hostMemoryBudgetMB": wall.resourceGuard.budgetMB,
            "committedMemoryMB": wall.committedMemoryMB,
            "bootQueue": [
                "maxConcurrent": wall.bootQueue.maxConcurrent,
                "active": wall.bootQueue.activeCount,
                "queued": wall.bootQueue.queuedCount,
            ],
            "machines": machines,
        ]
    }

    // MARK: - wall start / stop / pause / resume

    func wallStart(_ request: VPhoneLaunchpadControlRequest, emit: @escaping Emit) async throws -> Any {
        let targets = try await resolveWallTargets(request, runningOnlyForAll: false)
        let force = request.flag("force")
        let wait = request.flag("wait")
        let decision = wall.evaluateStart(targets)
        if case let .block(projectedMB, budgetMB, _) = decision, !force {
            throw VPhoneLaunchpadError(
                "Host memory limit exceeded (\(projectedMB) MB > \(budgetMB) MB budget). Pass --force to override.",
            )
        }
        if case let .warn(projectedMB, budgetMB) = decision {
            emit("warning: projected memory \(projectedMB) MB is close to budget \(budgetMB) MB")
        }

        if !wait {
            _ = wall.requestStart(targets, force: true)
            let rows: [[String: Any]] = targets.map { path in
                [
                    "name": path.name,
                    "libraryRoot": path.libraryRoot,
                    "ok": true,
                    "state": wall.bootQueue.isBooting(path) ? "booting" : "queued",
                ]
            }
            return batchEnvelope(command: "wall.start", results: rows)
        }

        emit("starting \(targets.count) machine(s) through boot queue (maxConcurrent=\(wall.bootQueue.maxConcurrent))…")
        let tasks = targets.map { target in
            (target, Task { @MainActor in await wall.startWallMachineAndWait(target, force: true) })
        }
        var outcomes: [VPhoneLaunchpadMachinePath: Bool] = [:]
        for (path, task) in tasks {
            let ok = await task.value
            outcomes[path] = ok
            emit("\(path.name): \(ok ? "ready" : "failed")")
        }
        let rows: [[String: Any]] = targets.map { path in
            let ok = outcomes[path] ?? false
            var entry: [String: Any] = [
                "name": path.name,
                "libraryRoot": path.libraryRoot,
                "ok": ok,
            ]
            if let ep = wall.endpoints[path] {
                entry["baseURL"] = ep.baseURL.absoluteString
            }
            if !ok {
                entry["error"] = wall.bootErrors[path] ?? "Failed to start machine"
            }
            return entry
        }
        return batchEnvelope(command: "wall.start", results: rows)
    }

    func wallStop(_ request: VPhoneLaunchpadControlRequest) async throws -> Any {
        let targets = try await resolveWallTargets(request, runningOnlyForAll: true)
        await wall.stopMachines(targets)
        let rows: [[String: Any]] = targets.map { path in
            let stopped = model.machines.state(of: path) == .stopped
            return [
                "name": path.name,
                "libraryRoot": path.libraryRoot,
                "ok": stopped,
                "state": stopped ? "stopped" : "running",
            ]
        }
        return batchEnvelope(command: "wall.stop", results: rows)
    }

    func wallPause(_ request: VPhoneLaunchpadControlRequest) async throws -> Any {
        let targets = try await resolveWallTargets(request, runningOnlyForAll: true)
        let outcomes = await wall.pauseMachines(targets)
        let rows: [[String: Any]] = targets.map { path in
            switch outcomes[path] {
            case .success:
                return ["name": path.name, "libraryRoot": path.libraryRoot, "ok": true, "paused": true]
            case let .failure(error):
                return ["name": path.name, "libraryRoot": path.libraryRoot, "ok": false, "error": VPhoneLaunchpadError.message(for: error)]
            case nil:
                return ["name": path.name, "libraryRoot": path.libraryRoot, "ok": false, "error": "No result"]
            }
        }
        return batchEnvelope(command: "wall.pause", results: rows)
    }

    func wallResume(_ request: VPhoneLaunchpadControlRequest) async throws -> Any {
        let targets = try await resolveWallTargets(request, runningOnlyForAll: true)
        let outcomes = await wall.resumeMachines(targets)
        let rows: [[String: Any]] = targets.map { path in
            switch outcomes[path] {
            case .success:
                return ["name": path.name, "libraryRoot": path.libraryRoot, "ok": true, "paused": false]
            case let .failure(error):
                return ["name": path.name, "libraryRoot": path.libraryRoot, "ok": false, "error": VPhoneLaunchpadError.message(for: error)]
            case nil:
                return ["name": path.name, "libraryRoot": path.libraryRoot, "ok": false, "error": "No result"]
            }
        }
        return batchEnvelope(command: "wall.resume", results: rows)
    }

    // MARK: - wall tap / swipe / key / paste

    func wallTap(_ request: VPhoneLaunchpadControlRequest) async throws -> Any {
        guard let xStr = request.option("x"), let yStr = request.option("y"),
              let x = Double(xStr), let y = Double(yStr),
              (0.0 ... 1.0).contains(x), (0.0 ... 1.0).contains(y)
        else {
            throw VPhoneLaunchpadError("wall tap requires --x and --y in 0..1 (normalized coordinates).")
        }
        let targets = try await resolveWallTargets(request, runningOnlyForAll: true)
        let point = VPhoneWallNormalizedPoint(x: x, y: y)
        var outcomes: [WallActionOutcome] = []
        await withTaskGroup(of: WallActionOutcome.self) { group in
            for path in targets {
                let isPaused = wall.pausedMachines.contains(path)
                let ep = wall.endpoints[path]
                group.addTask {
                    if isPaused {
                        return WallActionOutcome(path: path, ok: false, error: "machine is paused")
                    }
                    do {
                        if let ep {
                            let client = VPhoneAPIClient(baseURL: ep.baseURL, token: ep.token)
                            _ = try await client.call("input.touch", params: ["phase": .string("down"), "x": .number(point.x), "y": .number(point.y)])
                            try? await Task.sleep(for: .milliseconds(35))
                            _ = try await client.call("input.touch", params: ["phase": .string("up"), "x": .number(point.x), "y": .number(point.y)])
                        } else {
                            _ = try await VPhoneLaunchpadGuestSocket.send(
                                ["t": "rpc", "method": "input.touch", "params": ["phase": "down", "x": point.x, "y": point.y], "screen": false],
                                in: path.url,
                                timeout: 15,
                            )
                            try? await Task.sleep(for: .milliseconds(35))
                            _ = try await VPhoneLaunchpadGuestSocket.send(
                                ["t": "rpc", "method": "input.touch", "params": ["phase": "up", "x": point.x, "y": point.y], "screen": false],
                                in: path.url,
                                timeout: 15,
                            )
                        }
                        return WallActionOutcome(path: path, ok: true)
                    } catch {
                        return WallActionOutcome(path: path, ok: false, error: VPhoneLaunchpadError.message(for: error))
                    }
                }
            }
            for await item in group {
                outcomes.append(item)
            }
        }
        return orderedEnvelope(command: "wall.tap", outcomes: outcomes, order: targets)
    }

    func wallSwipe(_ request: VPhoneLaunchpadControlRequest) async throws -> Any {
        guard let fromRaw = request.option("from"), let toRaw = request.option("to"),
              let from = Self.parseNormalizedPair(fromRaw),
              let to = Self.parseNormalizedPair(toRaw)
        else {
            throw VPhoneLaunchpadError("wall swipe requires --from <x1,y1> and --to <x2,y2> in 0..1.")
        }
        let durationMs = request.option("ms").flatMap(Int.init) ?? 300
        let targets = try await resolveWallTargets(request, runningOnlyForAll: true)
        let clampedMs = max(60, min(5000, durationMs))
        let steps = max(4, min(25, clampedMs / 25))
        let stepMs = clampedMs / steps

        var outcomes: [WallActionOutcome] = []
        await withTaskGroup(of: WallActionOutcome.self) { group in
            for path in targets {
                let isPaused = wall.pausedMachines.contains(path)
                let ep = wall.endpoints[path]
                group.addTask {
                    if isPaused {
                        return WallActionOutcome(path: path, ok: false, error: "machine is paused")
                    }
                    do {
                        if let ep {
                            let client = VPhoneAPIClient(baseURL: ep.baseURL, token: ep.token)
                            _ = try await client.call("input.touch", params: ["phase": .string("down"), "x": .number(from.x), "y": .number(from.y)])
                            for idx in 1 ..< steps {
                                try? await Task.sleep(for: .milliseconds(stepMs))
                                let t = Double(idx) / Double(steps)
                                let nx = from.x + (to.x - from.x) * t
                                let ny = from.y + (to.y - from.y) * t
                                _ = try await client.call("input.touch", params: ["phase": .string("move"), "x": .number(nx), "y": .number(ny)])
                            }
                            try? await Task.sleep(for: .milliseconds(stepMs))
                            _ = try await client.call("input.touch", params: ["phase": .string("up"), "x": .number(to.x), "y": .number(to.y)])
                        } else {
                            _ = try await VPhoneLaunchpadGuestSocket.send(
                                ["t": "rpc", "method": "input.touch", "params": ["phase": "down", "x": from.x, "y": from.y], "screen": false],
                                in: path.url,
                                timeout: 15,
                            )
                            for idx in 1 ..< steps {
                                try? await Task.sleep(for: .milliseconds(stepMs))
                                let t = Double(idx) / Double(steps)
                                let nx = from.x + (to.x - from.x) * t
                                let ny = from.y + (to.y - from.y) * t
                                _ = try await VPhoneLaunchpadGuestSocket.send(
                                    ["t": "rpc", "method": "input.touch", "params": ["phase": "move", "x": nx, "y": ny], "screen": false],
                                    in: path.url,
                                    timeout: 15,
                                )
                            }
                            try? await Task.sleep(for: .milliseconds(stepMs))
                            _ = try await VPhoneLaunchpadGuestSocket.send(
                                ["t": "rpc", "method": "input.touch", "params": ["phase": "up", "x": to.x, "y": to.y], "screen": false],
                                in: path.url,
                                timeout: 15,
                            )
                        }
                        return WallActionOutcome(path: path, ok: true)
                    } catch {
                        return WallActionOutcome(path: path, ok: false, error: VPhoneLaunchpadError.message(for: error))
                    }
                }
            }
            for await item in group {
                outcomes.append(item)
            }
        }
        return orderedEnvelope(command: "wall.swipe", outcomes: outcomes, order: targets)
    }

    func wallKey(_ request: VPhoneLaunchpadControlRequest) async throws -> Any {
        let keyName = request.arguments[0]
        let targets = try await resolveWallTargets(request, runningOnlyForAll: true)
        var outcomes: [WallActionOutcome] = []
        await withTaskGroup(of: WallActionOutcome.self) { group in
            for path in targets {
                let isPaused = wall.pausedMachines.contains(path)
                group.addTask {
                    if isPaused {
                        return WallActionOutcome(path: path, ok: false, error: "machine is paused")
                    }
                    do {
                        _ = try await VPhoneLaunchpadGuestSocket.send(
                            ["t": "key", "name": keyName, "screen": false],
                            in: path.url,
                            timeout: 15,
                        )
                        return WallActionOutcome(path: path, ok: true)
                    } catch {
                        return WallActionOutcome(path: path, ok: false, error: VPhoneLaunchpadError.message(for: error))
                    }
                }
            }
            for await item in group {
                outcomes.append(item)
            }
        }
        return orderedEnvelope(command: "wall.key", outcomes: outcomes, order: targets)
    }

    func wallPaste(_ request: VPhoneLaunchpadControlRequest) async throws -> Any {
        let text = request.arguments[0]
        let targets = try await resolveWallTargets(request, runningOnlyForAll: true)
        var outcomes: [WallActionOutcome] = []
        await withTaskGroup(of: WallActionOutcome.self) { group in
            for path in targets {
                let isPaused = wall.pausedMachines.contains(path)
                group.addTask {
                    if isPaused {
                        return WallActionOutcome(path: path, ok: false, error: "machine is paused")
                    }
                    do {
                        _ = try await VPhoneLaunchpadGuestSocket.send(
                            ["t": "rpc", "method": "input.paste", "params": ["text": text], "screen": false],
                            in: path.url,
                            timeout: 15,
                        )
                        return WallActionOutcome(path: path, ok: true)
                    } catch {
                        return WallActionOutcome(path: path, ok: false, error: VPhoneLaunchpadError.message(for: error))
                    }
                }
            }
            for await item in group {
                outcomes.append(item)
            }
        }
        return orderedEnvelope(command: "wall.paste", outcomes: outcomes, order: targets)
    }

    // MARK: - wall rpc / screenshot

    func wallRPC(_ request: VPhoneLaunchpadControlRequest) async throws -> Any {
        let method = request.arguments[0]
        let paramsText = request.arguments.dropFirst().joined(separator: " ")
        let params: [String: Any]
        if paramsText.isEmpty {
            params = [:]
        } else if let obj = try? JSONSerialization.jsonObject(with: Data(paramsText.utf8)) as? [String: Any] {
            params = obj
        } else {
            throw VPhoneLaunchpadError("RPC params must be a JSON object.")
        }
        let targets = try await resolveWallTargets(request, runningOnlyForAll: true)
        let paramsData = try JSONSerialization.data(withJSONObject: params)
        var outcomes: [WallActionOutcome] = []
        await withTaskGroup(of: WallActionOutcome.self) { group in
            for path in targets {
                let isPaused = wall.pausedMachines.contains(path)
                group.addTask {
                    if isPaused {
                        return WallActionOutcome(path: path, ok: false, error: "machine is paused")
                    }
                    do {
                        let decodedParams = (try? JSONSerialization.jsonObject(with: paramsData) as? [String: Any]) ?? [:]
                        let reply = try await VPhoneLaunchpadGuestSocket.send(
                            ["t": "rpc", "method": method, "params": decodedParams, "screen": false],
                            in: path.url,
                            timeout: 60,
                        )
                        let resultValue = (reply as? [String: Any])?["result"] ?? reply
                        let encoded = try? JSONSerialization.data(withJSONObject: resultValue, options: .fragmentsAllowed)
                        return WallActionOutcome(path: path, ok: true, resultJSON: encoded)
                    } catch {
                        return WallActionOutcome(path: path, ok: false, error: VPhoneLaunchpadError.message(for: error))
                    }
                }
            }
            for await item in group {
                outcomes.append(item)
            }
        }
        return orderedEnvelope(command: "wall.rpc", outcomes: outcomes, order: targets)
    }

    func wallScreenshot(_ request: VPhoneLaunchpadControlRequest) async throws -> Any {
        guard let outDir = request.option("out-dir"), outDir.hasPrefix("/") else {
            throw VPhoneLaunchpadError("wall screenshot requires --out-dir <absolute directory path>.")
        }
        let format = (request.option("format") ?? "png").lowercased()
        guard format == "png" || format == "jpeg" || format == "jpg" else {
            throw VPhoneLaunchpadError("--format must be png or jpeg.")
        }
        let normalizedFormat = format == "jpg" ? "jpeg" : format
        let ext = normalizedFormat == "jpeg" ? "jpg" : "png"
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

        let targets = try await resolveWallTargets(request, runningOnlyForAll: true)
        var outcomes: [WallActionOutcome] = []
        await withTaskGroup(of: WallActionOutcome.self) { group in
            for path in targets {
                let isPaused = wall.pausedMachines.contains(path)
                let filePath = URL(fileURLWithPath: outDir, isDirectory: true)
                    .appendingPathComponent("\(path.name).\(ext)").path
                group.addTask {
                    if isPaused {
                        return WallActionOutcome(path: path, ok: false, error: "machine is paused")
                    }
                    do {
                        _ = try await VPhoneLaunchpadGuestSocket.send(
                            ["t": "screenshot", "path": filePath, "format": normalizedFormat],
                            in: path.url,
                            timeout: 30,
                        )
                        return WallActionOutcome(path: path, ok: true, outputPath: filePath)
                    } catch {
                        return WallActionOutcome(path: path, ok: false, error: VPhoneLaunchpadError.message(for: error))
                    }
                }
            }
            for await item in group {
                outcomes.append(item)
            }
        }
        return orderedEnvelope(command: "wall.screenshot", outcomes: outcomes, order: targets)
    }

    // MARK: - wall install-ipa / snapshot-revert

    func wallInstallIPA(_ request: VPhoneLaunchpadControlRequest, emit: @escaping Emit) async throws -> Any {
        let ipaPath = request.arguments[0]
        guard ipaPath.hasPrefix("/"), FileManager.default.fileExists(atPath: ipaPath) else {
            throw VPhoneLaunchpadError("IPA path must be an existing absolute file path.")
        }
        let targets = try await resolveWallTargets(request, runningOnlyForAll: true)
        let results = await wall.batch.installIPA(
            at: URL(fileURLWithPath: ipaPath),
            targets: targets,
            launchAfterInstall: request.flag("launch"),
            useInstalld: request.flag("installd"),
        ) { item in
            emit("\(item.id.name): \(Self.describe(item.state))")
        }
        return batchEnvelope(command: "wall.install-ipa", results: results.map(Self.encodeBatchResult))
    }

    func wallSnapshotRevert(_ request: VPhoneLaunchpadControlRequest, emit: @escaping Emit) async throws -> Any {
        let targets = try await resolveWallTargets(request, runningOnlyForAll: false)
        let mode: VPhoneWallBatchCoordinator.SnapshotTarget
        if let name = request.option("name"), !name.isEmpty {
            mode = .named(name)
        } else if request.flag("latest") {
            mode = .latest
        } else {
            throw VPhoneLaunchpadError("wall snapshot-revert requires --name <snapshot> or --latest.")
        }
        let results = await wall.batch.revertSnapshots(
            targets: targets,
            mode: mode,
            restartAfter: request.flag("restart"),
        ) { item in
            emit("\(item.id.name): \(Self.describe(item.state))")
        }
        return batchEnvelope(command: "wall.snapshot-revert", results: results.map(Self.encodeBatchResult))
    }

    // MARK: - Formatting Helpers

    private nonisolated static func parseNormalizedPair(_ raw: String) -> VPhoneWallNormalizedPoint? {
        let parts = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2,
              let x = Double(parts[0]), let y = Double(parts[1]),
              (0.0 ... 1.0).contains(x), (0.0 ... 1.0).contains(y)
        else { return nil }
        return VPhoneWallNormalizedPoint(x: x, y: y)
    }

    private nonisolated static func describe(_ state: VPhoneWallBatchItemResult.State) -> String {
        switch state {
        case .pending: "pending"
        case let .running(step, _): step
        case let .skipped(reason): "skipped (\(reason))"
        case let .succeeded(detail): detail.map { "ok (\($0))" } ?? "ok"
        case let .failed(message): "failed (\(message))"
        }
    }

    private nonisolated static func encodeBatchResult(_ item: VPhoneWallBatchItemResult) -> [String: Any] {
        var dict: [String: Any] = [
            "name": item.id.name,
            "libraryRoot": item.id.libraryRoot,
        ]
        switch item.state {
        case let .succeeded(detail):
            dict["ok"] = true
            if let detail { dict["detail"] = detail }
        case let .skipped(reason):
            dict["ok"] = false
            dict["skipped"] = true
            dict["error"] = reason
        case let .failed(message):
            dict["ok"] = false
            dict["error"] = message
        case .pending, .running:
            dict["ok"] = false
            dict["error"] = "incomplete"
        }
        return dict
    }
}
