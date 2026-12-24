import Foundation
import Observation
import VPhoneExternalAccessKit

/// Thread-safe holder used to publish a child PID into the log reader closure.
final nonisolated class VPhoneWallPIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: pid_t = 0
    var pid: pid_t {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

/// Orchestrates multi-machine batch workflows with per-machine fault isolation:
/// - Batch IPA install (fast `vphoned` `apps.install` path or `installd` via `ideviceinstaller`)
/// - Batch snapshot revert (`stop → revert → optional queued restart`)
/// - One-click pause (balloon `reclaim_now` → `pause`) and resume
@Observable
final class VPhoneWallBatchCoordinator {
    typealias Path = VPhoneLaunchpadMachinePath

    enum SnapshotTarget: Sendable {
        case named(String)
        case latest
    }

    struct SnapshotInventory: Sendable {
        let snapshotsByMachine: [Path: [VPhoneLaunchpadMachineSnapshot]]
        let commonNames: [String]
        let errors: [Path: String]
    }

    private(set) var isRunning = false
    private(set) var title = ""
    private(set) var results: [VPhoneWallBatchItemResult] = []

    private let library: VPhoneLaunchpadMachineLibrary
    private let endpointProvider: (Path) -> VPhoneWallEndpoint?
    private let pausedProvider: (Path) -> Bool
    private let restartHandler: (Path) async -> Bool

    init(
        library: VPhoneLaunchpadMachineLibrary,
        endpointProvider: @escaping (Path) -> VPhoneWallEndpoint?,
        pausedProvider: @escaping (Path) -> Bool,
        restartHandler: @escaping (Path) async -> Bool,
    ) {
        self.library = library
        self.endpointProvider = endpointProvider
        self.pausedProvider = pausedProvider
        self.restartHandler = restartHandler
    }

    // MARK: - Batch IPA Install

    @discardableResult
    func installIPA(
        at ipaURL: URL,
        targets: [Path],
        launchAfterInstall: Bool = false,
        useInstalld: Bool = false,
        onProgress: (@MainActor @Sendable (VPhoneWallBatchItemResult) -> Void)? = nil,
    ) async -> [VPhoneWallBatchItemResult] {
        isRunning = true
        title = String(localized: "Installing \(ipaURL.lastPathComponent)")
        results = targets.map { VPhoneWallBatchItemResult(id: $0, state: .pending) }
        defer { isRunning = false }

        let semaphore = VPhoneWallAsyncSemaphore(value: 3)
        let tasks = targets.map { target in
            Task { @MainActor in
                let outcome = await self.installSingleIPA(
                    ipaURL: ipaURL,
                    target: target,
                    launchAfterInstall: launchAfterInstall,
                    useInstalld: useInstalld,
                    semaphore: semaphore,
                    onProgress: onProgress,
                )
                self.updateResult(target, state: outcome, onProgress: onProgress)
            }
        }
        for task in tasks {
            await task.value
        }
        return results
    }

    private func installSingleIPA(
        ipaURL: URL,
        target: Path,
        launchAfterInstall: Bool,
        useInstalld: Bool,
        semaphore: VPhoneWallAsyncSemaphore,
        onProgress: (@MainActor @Sendable (VPhoneWallBatchItemResult) -> Void)?,
    ) async -> VPhoneWallBatchItemResult.State {
        guard library.state(of: target) == .running else {
            return .skipped(reason: String(localized: "Machine is not running"))
        }
        guard !pausedProvider(target) else {
            return .skipped(reason: String(localized: "Machine is paused"))
        }

        await semaphore.wait()
        defer { Task { await semaphore.signal() } }

        if useInstalld {
            updateResult(target, state: .running(step: String(localized: "Installing via installd…"), progress: nil), onProgress: onProgress)
            return await installViaInstalld(ipaURL: ipaURL, target: target, launchAfterInstall: launchAfterInstall)
        }

        guard let endpoint = endpointProvider(target) else {
            // Fall back to vphone.sock push + rpc apps.install for externally launched VMs.
            return await installViaGuestSocket(ipaURL: ipaURL, target: target, launchAfterInstall: launchAfterInstall, onProgress: onProgress)
        }

        let client = VPhoneAPIClient(baseURL: endpoint.baseURL, token: endpoint.token)
        let remotePath = "/tmp/vphone-wall-\(UUID().uuidString).ipa"
        do {
            updateResult(target, state: .running(step: String(localized: "Uploading IPA…"), progress: 0.35), onProgress: onProgress)
            _ = try await client.uploadFile(from: ipaURL, toGuestPath: remotePath, permissions: "644")

            updateResult(target, state: .running(step: String(localized: "Installing app…"), progress: 0.75), onProgress: onProgress)
            let reply = try await client.call("apps.install", params: ["path": .string(remotePath)])
            _ = try? await client.call("files.delete", params: ["path": .string(remotePath)])

            let bundleID = Self.extractBundleID(from: reply)
            if launchAfterInstall, let bundleID {
                updateResult(target, state: .running(step: String(localized: "Launching \(bundleID)…"), progress: 0.92), onProgress: onProgress)
                _ = try? await client.call("apps.launch", params: ["bundle_id": .string(bundleID)])
            }
            return .succeeded(detail: bundleID ?? ipaURL.lastPathComponent)
        } catch {
            _ = try? await client.call("files.delete", params: ["path": .string(remotePath)])
            return .failed(message: VPhoneLaunchpadError.message(for: error))
        }
    }

    private func installViaGuestSocket(
        ipaURL: URL,
        target: Path,
        launchAfterInstall: Bool,
        onProgress: (@MainActor @Sendable (VPhoneWallBatchItemResult) -> Void)?,
    ) async -> VPhoneWallBatchItemResult.State {
        let remotePath = "/tmp/vphone-wall-\(UUID().uuidString).ipa"
        do {
            updateResult(target, state: .running(step: String(localized: "Pushing IPA…"), progress: 0.35), onProgress: onProgress)
            _ = try await VPhoneLaunchpadGuestSocket.send(
                ["t": "push", "local": ipaURL.path, "path": remotePath, "mode": "644"],
                in: target.url,
                timeout: 180,
            )
            updateResult(target, state: .running(step: String(localized: "Installing app…"), progress: 0.75), onProgress: onProgress)
            let reply = try await VPhoneLaunchpadGuestSocket.send(
                ["t": "rpc", "method": "apps.install", "params": ["path": remotePath]],
                in: target.url,
                timeout: 180,
            )
            _ = try? await VPhoneLaunchpadGuestSocket.send(
                ["t": "rpc", "method": "files.delete", "params": ["path": remotePath]],
                in: target.url,
                timeout: 15,
            )
            let bundleID = Self.extractBundleID(fromAny: reply)
            if launchAfterInstall, let bundleID {
                _ = try? await VPhoneLaunchpadGuestSocket.send(
                    ["t": "rpc", "method": "apps.launch", "params": ["bundle_id": bundleID]],
                    in: target.url,
                    timeout: 30,
                )
            }
            return .succeeded(detail: bundleID ?? ipaURL.lastPathComponent)
        } catch {
            return .failed(message: VPhoneLaunchpadError.message(for: error))
        }
    }

    private func installViaInstalld(
        ipaURL: URL,
        target: Path,
        launchAfterInstall: Bool,
    ) async -> VPhoneWallBatchItemResult.State {
        let muxSocket = target.url.appendingPathComponent("vphone-usbmuxd.sock").path
        guard FileManager.default.fileExists(atPath: muxSocket) else {
            return .failed(message: String(localized: "Missing vphone-usbmuxd.sock for installd installation"))
        }
        guard let udid = library.machines.first(where: { $0.path == target })?.udid, !udid.isEmpty else {
            return .failed(message: String(localized: "Machine UDID is unknown"))
        }
        guard let toolPath = Self.locateExecutable("ideviceinstaller") else {
            return .failed(message: String(localized: "ideviceinstaller was not found on this Mac"))
        }

        let outcome: Result<String, Error> = await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: toolPath)
            process.arguments = ["-u", udid, "install", ipaURL.path]
            var env = ProcessInfo.processInfo.environment
            env["USBMUXD_SOCKET_ADDRESS"] = "UNIX:\(muxSocket)"
            process.environment = env
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let output = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if process.terminationStatus == 0 {
                    return .success(output)
                }
                return .failure(VPhoneLaunchpadError("ideviceinstaller exited with status \(process.terminationStatus)", detail: output))
            } catch {
                return .failure(error)
            }
        }.value

        switch outcome {
        case .success:
            if launchAfterInstall, let endpoint = endpointProvider(target) {
                let client = VPhoneAPIClient(baseURL: endpoint.baseURL, token: endpoint.token)
                _ = try? await client.call("apps.refresh")
            }
            return .succeeded(detail: String(localized: "Installed via installd"))
        case let .failure(error):
            return .failed(message: VPhoneLaunchpadError.message(for: error))
        }
    }

    // MARK: - Batch Snapshot Revert

    func scanSnapshots(for targets: [Path]) async -> SnapshotInventory {
        var map: [Path: [VPhoneLaunchpadMachineSnapshot]] = [:]
        var errors: [Path: String] = [:]
        for target in targets {
            do {
                map[target] = try await library.snapshots(of: target)
            } catch {
                errors[target] = VPhoneLaunchpadError.message(for: error)
                map[target] = []
            }
        }
        var common: [String] = []
        if let first = targets.first, let firstList = map[first] {
            let sets = targets.dropFirst().map { Set((map[$0] ?? []).map(\.name)) }
            common = firstList.map(\.name).filter { name in
                sets.allSatisfy { $0.contains(name) }
            }
        }
        return SnapshotInventory(snapshotsByMachine: map, commonNames: common, errors: errors)
    }

    @discardableResult
    func revertSnapshots(
        targets: [Path],
        mode: SnapshotTarget,
        restartAfter: Bool,
        onProgress: (@MainActor @Sendable (VPhoneWallBatchItemResult) -> Void)? = nil,
    ) async -> [VPhoneWallBatchItemResult] {
        isRunning = true
        title = String(localized: "Reverting Snapshots")
        results = targets.map { VPhoneWallBatchItemResult(id: $0, state: .pending) }
        defer { isRunning = false }

        let inventory = await scanSnapshots(for: targets)
        let revertSemaphore = VPhoneWallAsyncSemaphore(value: 2)

        let tasks = targets.map { target in
            Task { @MainActor in
                let outcome = await self.revertSingleSnapshot(
                    target: target,
                    snapshots: inventory.snapshotsByMachine[target] ?? [],
                    scanError: inventory.errors[target],
                    mode: mode,
                    restartAfter: restartAfter,
                    revertSemaphore: revertSemaphore,
                    onProgress: onProgress,
                )
                self.updateResult(target, state: outcome, onProgress: onProgress)
            }
        }
        for task in tasks {
            await task.value
        }
        return results
    }

    private func revertSingleSnapshot(
        target: Path,
        snapshots: [VPhoneLaunchpadMachineSnapshot],
        scanError: String?,
        mode: SnapshotTarget,
        restartAfter: Bool,
        revertSemaphore: VPhoneWallAsyncSemaphore,
        onProgress: (@MainActor @Sendable (VPhoneWallBatchItemResult) -> Void)?,
    ) async -> VPhoneWallBatchItemResult.State {
        if let scanError {
            return .failed(message: scanError)
        }
        let chosenName: String?
        switch mode {
        case let .named(name):
            chosenName = snapshots.contains(where: { $0.name == name }) ? name : nil
        case .latest:
            chosenName = snapshots.max(by: { $0.created < $1.created })?.name ?? snapshots.last?.name
        }
        guard let snapshotName = chosenName else {
            return .skipped(reason: String(localized: "Matching snapshot not found"))
        }

        // Step 1: Stop VM if running or paused.
        if library.state(of: target) != .stopped {
            updateResult(target, state: .running(step: String(localized: "Stopping…"), progress: 0.2), onProgress: onProgress)
            await library.stop(target)
            // Poll briefly until the disk lock releases.
            for _ in 0 ..< 40 where library.state(of: target) != .stopped {
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard library.state(of: target) == .stopped else {
                return .failed(message: String(localized: "Machine did not stop before revert"))
            }
        }

        // Step 2: Revert snapshot under APFS concurrency limit (max 2).
        await revertSemaphore.wait()
        let revertError: String?
        do {
            updateResult(target, state: .running(step: String(localized: "Reverting to \(snapshotName)…"), progress: 0.6), onProgress: onProgress)
            try await library.revertSnapshot(of: target, to: snapshotName)
            revertError = nil
        } catch {
            revertError = VPhoneLaunchpadError.message(for: error)
        }
        await revertSemaphore.signal()

        if let revertError {
            return .failed(message: revertError)
        }

        // Step 3: Optionally restart in Device Wall mode via BootQueue.
        if restartAfter {
            updateResult(target, state: .running(step: String(localized: "Restarting…"), progress: 0.85), onProgress: onProgress)
            let ok = await restartHandler(target)
            if !ok {
                return .failed(message: String(localized: "Reverted to \(snapshotName), but restart failed"))
            }
        }
        return .succeeded(detail: snapshotName)
    }

    // MARK: - Helpers

    private func updateResult(
        _ target: Path,
        state: VPhoneWallBatchItemResult.State,
        onProgress: (@MainActor @Sendable (VPhoneWallBatchItemResult) -> Void)?,
    ) {
        if let idx = results.firstIndex(where: { $0.id == target }) {
            results[idx].state = state
            onProgress?(results[idx])
        }
    }

    nonisolated static func extractBundleID(from value: VPhoneJSONValue) -> String? {
        guard case let .object(dict) = value else { return nil }
        for key in ["bundle_id", "bundleID", "bundleIdentifier"] {
            if case let .string(id) = dict[key], !id.isEmpty {
                return id
            }
        }
        if let nested = dict["app"] {
            return extractBundleID(from: nested)
        }
        return nil
    }

    nonisolated static func extractBundleID(fromAny any: Any) -> String? {
        guard let dict = any as? [String: Any] else { return nil }
        if let res = dict["result"] {
            return extractBundleID(fromAny: res)
        }
        for key in ["bundle_id", "bundleID", "bundleIdentifier"] {
            if let id = dict[key] as? String, !id.isEmpty {
                return id
            }
        }
        if let app = dict["app"] {
            return extractBundleID(fromAny: app)
        }
        return nil
    }

    nonisolated private static func locateExecutable(_ name: String) -> String? {
        let candidates = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }
}

// MARK: - Async Semaphore

actor VPhoneWallAsyncSemaphore {
    private var permits: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(value: Int) {
        permits = max(1, value)
    }

    func wait() async {
        if permits > 0 {
            permits -= 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func signal() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            permits += 1
        }
    }
}
