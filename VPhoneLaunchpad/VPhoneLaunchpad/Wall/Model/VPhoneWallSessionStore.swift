import Darwin
import Foundation
import Observation
import Security
import VPhoneExternalAccessKit

/// Central state store for Device Wall mode: manages wall-started VM endpoints,
/// persistent `0600` reconnect cache, telemetry polling, boot queue, resource
/// guard, group sync, input router, and batch operations.
@Observable
final class VPhoneWallSessionStore {
    typealias Path = VPhoneLaunchpadMachinePath

    private static let viewModeKey = "VPhoneLaunchpadViewMode"
    private static let cardWidthKey = "VPhoneLaunchpadWallCardWidth"

    var viewMode: VPhoneWallViewMode {
        didSet {
            UserDefaults.standard.set(viewMode.rawValue, forKey: Self.viewModeKey)
            pacer.isWallViewActive = (viewMode == .wall)
        }
    }

    var cardWidth: CGFloat {
        didSet {
            let clamped = min(360, max(180, cardWidth))
            if cardWidth != clamped {
                cardWidth = clamped
                return
            }
            UserDefaults.standard.set(Double(cardWidth), forKey: Self.cardWidthKey)
            pacer.cardWidthPoints = cardWidth
        }
    }

    var filter: VPhoneWallFilter = .all
    var searchText = ""

    private(set) var endpoints: [Path: VPhoneWallEndpoint] = [:]
    private(set) var pausedMachines: Set<Path> = []
    private(set) var telemetry: [Path: VPhoneWallTelemetry] = [:]
    private(set) var bootErrors: [Path: String] = [:]

    let pacer = VPhoneWallFramePacer()
    let resourceGuard = VPhoneWallResourceGuard()
    let bootQueue = VPhoneWallBootQueue()
    let sync = VPhoneWallSyncController()
    let inputRouter = VPhoneWallInputRouter()
    let systemMetrics = VPhoneWallSystemMetrics()
    @ObservationIgnored
    private(set) lazy var batch = VPhoneWallBatchCoordinator(
        library: library,
        endpointProvider: { [weak self] in self?.endpoints[$0] },
        pausedProvider: { [weak self] in self?.pausedMachines.contains($0) ?? false },
        restartHandler: { [weak self] path in
            guard let self else { return false }
            return await self.startWallMachineAndWait(path, force: true)
        },
    )

    private let library: VPhoneLaunchpadMachineLibrary
    @ObservationIgnored
    private var telemetryTask: Task<Void, Never>?
    @ObservationIgnored
    private var apiPortContinuations: [Path: CheckedContinuation<(URL, pid_t)?, Never>] = [:]

    init(library: VPhoneLaunchpadMachineLibrary) {
        self.library = library
        let savedMode = UserDefaults.standard.string(forKey: Self.viewModeKey).flatMap(VPhoneWallViewMode.init)
        viewMode = savedMode ?? .list
        let savedWidth = UserDefaults.standard.double(forKey: Self.cardWidthKey)
        cardWidth = savedWidth >= 180 && savedWidth <= 360 ? CGFloat(savedWidth) : 240
        pacer.isWallViewActive = (viewMode == .wall)
        pacer.cardWidthPoints = cardWidth
        bootQueue.bootHandler = { [weak self] path, reportStage in
            guard let self else { return false }
            return await self.executeBoot(path, reportStage: reportStage)
        }
    }

    // MARK: - Lifecycle

    func startMonitoring() {
        Task { await restoreSavedEndpoints() }
        telemetryTask?.cancel()
        telemetryTask = Task { @MainActor [weak self] in
            // Quick initial warm-up so host CPU % delta populates immediately on launch.
            await self?.refreshTelemetry()
            try? await Task.sleep(for: .milliseconds(450))
            while !Task.isCancelled {
                await self?.refreshTelemetry()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func stopMonitoring() {
        telemetryTask?.cancel()
        telemetryTask = nil
        inputRouter.closeAll()
    }

    // MARK: - Derived State

    func phase(of machine: Path) -> VPhoneWallMachinePhase {
        if library.panicked.contains(machine) {
            return .panicked
        }
        if let stage = bootQueue.stage(of: machine) {
            return .booting(stage: stage)
        }
        if let pos = bootQueue.position(of: machine) {
            return .queued(position: pos)
        }
        switch library.state(of: machine) {
        case .stopped:
            return .stopped
        case let .busy(activity):
            return .booting(stage: activity)
        case .running:
            if pausedMachines.contains(machine) {
                return .paused
            }
            if let endpoint = endpoints[machine] {
                return .running(mode: .wall(endpoint))
            }
            return .running(mode: .externalWindow)
        }
    }

    func filteredMachines() -> [VPhoneLaunchpadMachine] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return library.machines.filter { machine in
            if !query.isEmpty {
                let hay = "\(machine.name) \(machine.restoreInfo?.device ?? "") \(machine.restoreInfo?.ios.version ?? "")".lowercased()
                guard hay.contains(query) else { return false }
            }
            switch filter {
            case .all:
                return true
            case .running:
                return library.state(of: machine.path) == .running && !pausedMachines.contains(machine.path)
            case .paused:
                return pausedMachines.contains(machine.path)
            case .stopped:
                return library.state(of: machine.path) == .stopped
            }
        }
    }

    var activeMemoryPaths: Set<Path> {
        let running = Set(library.machines.map(\.path).filter { library.state(of: $0) == .running })
        return running.union(bootQueue.activeOrQueuedPaths)
    }

    var committedMemoryMB: Int {
        resourceGuard.committedMB(
            machines: library.machines,
            activePaths: activeMemoryPaths,
            telemetry: telemetry,
        )
    }

    var eligibleSyncRunningPaths: Set<Path> {
        Set(endpoints.keys.filter { library.state(of: $0) == .running && !pausedMachines.contains($0) })
    }

    func updateStreamTelemetry(
        for machine: Path,
        fps: Double,
        sourceWidth: Int,
        sourceHeight: Int,
        transport: VPhoneWallTelemetry.FrameTransport,
    ) {
        var item = telemetry[machine] ?? VPhoneWallTelemetry()
        item.currentFPS = fps
        if sourceWidth > 0, sourceHeight > 0 {
            item.sourceWidth = sourceWidth
            item.sourceHeight = sourceHeight
        }
        item.transport = transport
        telemetry[machine] = item
    }

    // MARK: - Start / Boot Queue

    func evaluateStart(_ paths: [Path]) -> VPhoneWallGuardDecision {
        let toAdd = paths.filter { library.state(of: $0) == .stopped && !bootQueue.isTracked($0) }
        return resourceGuard.evaluateStart(
            adding: toAdd,
            machines: library.machines,
            activePaths: activeMemoryPaths,
            telemetry: telemetry,
        )
    }

    /// Evaluates resource guard; if allowed (or `force == true`), enqueues into `bootQueue`.
    /// Returns the guard decision so callers can display a block/warn UI when needed.
    @discardableResult
    func requestStart(_ paths: [Path], force: Bool = false) -> VPhoneWallGuardDecision {
        let toStart = paths.filter { library.state(of: $0) == .stopped && !bootQueue.isTracked($0) }
        let decision = evaluateStart(toStart)
        if decision.isBlocked, !force {
            return decision
        }
        for path in toStart {
            bootErrors.removeValue(forKey: path)
        }
        bootQueue.enqueue(toStart)
        return decision
    }

    func startWallMachineAndWait(_ machine: Path, force: Bool = false) async -> Bool {
        if library.state(of: machine) == .running, endpoints[machine] != nil {
            return true
        }
        let decision = evaluateStart([machine])
        if decision.isBlocked, !force {
            bootErrors[machine] = "已达宿主机内存安全上限"
            return false
        }
        bootErrors.removeValue(forKey: machine)
        return await bootQueue.enqueueAndWait(machine)
    }

    /// Restarts an externally-launched running VM into Device Wall mode.
    func switchToWallMode(_ machine: Path) async {
        if library.state(of: machine) == .running {
            await library.stop(machine)
            for _ in 0 ..< 40 where library.state(of: machine) != .stopped {
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        _ = requestStart([machine], force: false)
    }

    private func executeBoot(
        _ machine: Path,
        reportStage: @escaping @MainActor (String) -> Void,
    ) async -> Bool {
        let token = Self.generateToken()
        reportStage("正在启动虚拟机…")

        var earlyResult: (URL, pid_t)?
        let startResult = await library.startForWall(
            machine,
            token: token,
            onAPIPort: { [weak self] url, pid in
                guard let self else { return }
                if let cont = self.apiPortContinuations.removeValue(forKey: machine) {
                    cont.resume(returning: (url, pid))
                } else {
                    earlyResult = (url, pid)
                }
            },
            onExit: { [weak self] _ in
                guard let self else { return }
                if let cont = self.apiPortContinuations.removeValue(forKey: machine) {
                    cont.resume(returning: nil)
                }
                self.handleMachineStopped(machine)
            },
        )

        switch startResult {
        case let .failure(error):
            bootErrors[machine] = VPhoneLaunchpadError.message(for: error)
            return false
        case .success:
            break
        }

        reportStage("等待 API 端口就绪…")
        let bound: (URL, pid_t)?
        if let earlyResult {
            bound = earlyResult
        } else {
            bound = await waitForAPIPort(machine, timeoutSeconds: 45)
        }

        guard let (baseURL, pid) = bound else {
            if Task.isCancelled {
                await library.stop(machine)
            } else {
                bootErrors[machine] = "等待 API 监听端口超时"
            }
            return false
        }

        let endpoint = VPhoneWallEndpoint(
            machinePath: machine,
            pid: pid,
            baseURL: baseURL,
            token: token,
            controlSocketPath: machine.url.appendingPathComponent("vphone.sock").path,
        )
        endpoints[machine] = endpoint
        inputRouter.register(endpoint: endpoint)
        saveEndpointsCache()

        reportStage("等待 vphoned 响应…")
        let healthy = await waitForHealth(endpoint: endpoint, machine: machine, timeoutSeconds: 150)
        if !healthy {
            if library.panicked.contains(machine) {
                bootErrors[machine] = "启动过程中发生内核异常"
            } else if Task.isCancelled {
                await library.stop(machine)
            } else {
                bootErrors[machine] = "等待 vphoned 响应超时"
            }
            return false
        }
        bootErrors.removeValue(forKey: machine)
        return true
    }

    private func waitForAPIPort(_ machine: Path, timeoutSeconds: Int) async -> (URL, pid_t)? {
        let timerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            if let cont = self?.apiPortContinuations.removeValue(forKey: machine) {
                cont.resume(returning: nil)
            }
        }
        let result: (URL, pid_t)? = await withCheckedContinuation { continuation in
            apiPortContinuations[machine] = continuation
        }
        timerTask.cancel()
        return result
    }

    private func waitForHealth(
        endpoint: VPhoneWallEndpoint,
        machine: Path,
        timeoutSeconds: Int,
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
        while Date() < deadline && !Task.isCancelled {
            if library.panicked.contains(machine) || library.state(of: machine) == .stopped {
                return false
            }
            if await Self.probeHealth(endpoint: endpoint) {
                return true
            }
            try? await Task.sleep(for: .seconds(1))
        }
        return false
    }

    // MARK: - Pause (with Balloon Reclaim) / Resume / Stop

    /// Reclaims idle guest memory via VirtIO balloon (`reclaim_now`) before
    /// pausing vCPUs so paused VMs hold near-zero CPU and reduced RAM.
    @discardableResult
    func pauseMachine(_ machine: Path) async -> Result<Void, Error> {
        guard library.state(of: machine) == .running else {
            return .failure(VPhoneLaunchpadError("Machine is not running"))
        }
        inputRouter.endActiveTouchIfNeeded()
        // Step 1: best-effort balloon reclaim before pausing.
        await reclaimBalloonBeforePause(machine)
        // Step 2: pause vCPUs via vphone.sock.
        do {
            _ = try await VPhoneLaunchpadGuestSocket.send(["t": "pause"], in: machine.url, timeout: 15)
            pausedMachines.insert(machine)
            pacer.setPausedMachines(pausedMachines)
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    @discardableResult
    func resumeMachine(_ machine: Path) async -> Result<Void, Error> {
        guard library.state(of: machine) == .running else {
            return .failure(VPhoneLaunchpadError("Machine is not running"))
        }
        do {
            _ = try await VPhoneLaunchpadGuestSocket.send(["t": "resume"], in: machine.url, timeout: 15)
            pausedMachines.remove(machine)
            pacer.setPausedMachines(pausedMachines)
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    func pauseMachines(_ targets: [Path]) async -> [Path: Result<Void, Error>] {
        let tasks = targets.map { target in
            (target, Task { @MainActor in await self.pauseMachine(target) })
        }
        var outcomes: [Path: Result<Void, Error>] = [:]
        for (target, task) in tasks {
            outcomes[target] = await task.value
        }
        return outcomes
    }

    func resumeMachines(_ targets: [Path]) async -> [Path: Result<Void, Error>] {
        let tasks = targets.map { target in
            (target, Task { @MainActor in await self.resumeMachine(target) })
        }
        var outcomes: [Path: Result<Void, Error>] = [:]
        for (target, task) in tasks {
            outcomes[target] = await task.value
        }
        return outcomes
    }

    func pauseAllRunning() async {
        let targets = library.machines.map(\.path).filter {
            library.state(of: $0) == .running && !pausedMachines.contains($0)
        }
        _ = await pauseMachines(targets)
    }

    func resumeAllPaused() async {
        let targets = Array(pausedMachines)
        _ = await resumeMachines(targets)
    }

    func stopMachines(_ targets: [Path]) async {
        for target in targets {
            bootQueue.cancel(target)
        }
        let tasks = targets.filter { library.state(of: $0) == .running }.map { target in
            Task { @MainActor in
                await self.library.stop(target)
                self.handleMachineStopped(target)
            }
        }
        for task in tasks {
            await task.value
        }
    }

    func reclaimMemoryNow(_ machine: Path) async {
        await reclaimBalloonBeforePause(machine)
        await refreshBalloon(for: machine)
    }

    private func reclaimBalloonBeforePause(_ machine: Path) async {
        guard let reply = try? await VPhoneLaunchpadGuestSocket.send(["t": "balloon"], in: machine.url, timeout: 2) as? [String: Any],
              let result = reply["result"] as? [String: Any],
              let minMB = (result["min_mb"] as? NSNumber)?.intValue,
              minMB > 0
        else { return }
        _ = try? await VPhoneLaunchpadGuestSocket.send(
            ["t": "balloon", "target_mb": minMB, "reclaim_now": true],
            in: machine.url,
            timeout: 3,
        )
    }

    private func handleMachineStopped(_ machine: Path) {
        endpoints.removeValue(forKey: machine)
        pausedMachines.remove(machine)
        telemetry.removeValue(forKey: machine)
        inputRouter.remove(machine)
        pacer.setPausedMachines(pausedMachines)
        saveEndpointsCache()
    }

    // MARK: - Telemetry & External State Sync

    func refreshTelemetry() async {
        let validPaths = Set(library.machines.map(\.path))
        sync.prune(valid: validPaths)
        pacer.setTrackedMachines(validPaths)

        // Prune endpoints whose VM has stopped externally.
        var endpointsChanged = false
        for path in Array(endpoints.keys) where !validPaths.contains(path) || library.state(of: path) == .stopped {
            endpoints.removeValue(forKey: path)
            pausedMachines.remove(path)
            telemetry.removeValue(forKey: path)
            inputRouter.remove(path)
            endpointsChanged = true
        }
        if endpointsChanged {
            pacer.setPausedMachines(pausedMachines)
            saveEndpointsCache()
        }

        // Poll balloon telemetry on running machines (lightweight local socket).
        let running = library.machines.map(\.path).filter { library.state(of: $0) == .running }
        var wallPIDs: Set<pid_t> = []
        var otherPIDs: Set<pid_t> = []
        for path in running {
            await refreshBalloon(for: path)
            let pids = library.runningPIDs(of: path)
            if endpoints[path] != nil, !pausedMachines.contains(path) {
                wallPIDs.formUnion(pids)
                if pids.isEmpty, let epPID = endpoints[path]?.pid, epPID > 0 {
                    wallPIDs.insert(epPID)
                }
            } else {
                otherPIDs.formUnion(pids)
            }
        }
        systemMetrics.refresh(machines: library.machines, wallPIDs: wallPIDs, otherVMPIDs: otherPIDs)
    }

    private func refreshBalloon(for machine: Path) async {
        guard FileManager.default.fileExists(atPath: machine.url.appendingPathComponent("vphone.sock").path) else {
            return
        }
        guard let reply = try? await VPhoneLaunchpadGuestSocket.send(["t": "balloon"], in: machine.url, timeout: 2) as? [String: Any],
              let result = reply["result"] as? [String: Any]
        else { return }

        var item = telemetry[machine] ?? VPhoneWallTelemetry()
        item.currentMemoryMB = (result["current_mb"] as? NSNumber)?.intValue
        item.targetMemoryMB = (result["target_mb"] as? NSNumber)?.intValue
        item.minMemoryMB = (result["min_mb"] as? NSNumber)?.intValue
        item.balloonSupported = ((result["attached"] as? Bool) ?? false) || ((item.minMemoryMB ?? 0) > 0)
        telemetry[machine] = item
    }

    // MARK: - Persistent Endpoint Cache (0600)

    private static var cacheURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/vphone-launchpad/wall-endpoints.json")
    }

    private func saveEndpointsCache() {
        let list = Array(endpoints.values)
        let url = Self.cacheURL
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(list) else { return }
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let tmp = dir.appendingPathComponent(".wall-endpoints-\(UUID().uuidString).tmp")
            let fd = open(tmp.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
            guard fd >= 0 else { return }
            _ = data.withUnsafeBytes { buf in
                Darwin.write(fd, buf.baseAddress, buf.count)
            }
            fchmod(fd, 0o600)
            close(fd)
            _ = rename(tmp.path, url.path)
        }
    }

    private func restoreSavedEndpoints() async {
        let url = Self.cacheURL
        let saved: [VPhoneWallEndpoint] = await Task.detached {
            guard let data = try? Data(contentsOf: url),
                  let decoded = try? JSONDecoder().decode([VPhoneWallEndpoint].self, from: data)
            else { return [] }
            return decoded
        }.value
        guard !saved.isEmpty else { return }

        var restoredAny = false
        for ep in saved {
            let path = ep.machinePath
            guard endpoints[path] == nil else { continue }
            guard FileManager.default.fileExists(atPath: ep.controlSocketPath) else { continue }
            if await Self.probeHealth(endpoint: ep) {
                endpoints[path] = ep
                inputRouter.register(endpoint: ep)
                restoredAny = true
            }
        }
        if restoredAny {
            saveEndpointsCache()
        }
    }

    // MARK: - Helpers

    nonisolated static func probeHealth(endpoint: VPhoneWallEndpoint) async -> Bool {
        var req = URLRequest(url: endpoint.baseURL.appending(path: "v1/health"))
        req.timeoutInterval = 2
        req.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        do {
            let (_, response) = try await URLSession.shared.data(for: req)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    nonisolated static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
