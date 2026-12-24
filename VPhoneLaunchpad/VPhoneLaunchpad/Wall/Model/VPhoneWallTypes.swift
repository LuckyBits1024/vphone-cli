import Foundation

// MARK: - View Mode & Filter

nonisolated enum VPhoneWallViewMode: String, Sendable {
    case list
    case wall
}

nonisolated enum VPhoneWallFilter: String, CaseIterable, Sendable {
    case all
    case running
    case paused
    case stopped

    var title: String {
        switch self {
        case .all: String(localized: "All")
        case .running: String(localized: "Running")
        case .paused: String(localized: "Paused")
        case .stopped: String(localized: "Stopped")
        }
    }
}

// MARK: - Endpoint & Phase

/// Connection metadata for a VM started in Device Wall mode
/// (`--headless --api-listen 127.0.0.1:0` with a per-launch token).
nonisolated struct VPhoneWallEndpoint: Codable, Equatable, Sendable {
    let libraryRoot: String
    let name: String
    let pid: Int32
    let baseURL: URL
    let token: String
    let controlSocketPath: String
    let startedAt: Date

    var machinePath: VPhoneLaunchpadMachinePath {
        VPhoneLaunchpadMachinePath(libraryRoot: libraryRoot, name: name)
    }

    init(
        machinePath: VPhoneLaunchpadMachinePath,
        pid: Int32,
        baseURL: URL,
        token: String,
        controlSocketPath: String,
        startedAt: Date = Date(),
    ) {
        libraryRoot = machinePath.libraryRoot
        name = machinePath.name
        self.pid = pid
        self.baseURL = baseURL
        self.token = token
        self.controlSocketPath = controlSocketPath
        self.startedAt = startedAt
    }

    static func parseAPIListenURL(in line: String) -> URL? {
        let marker = "[api] HTTP/WebSocket API:"
        guard let range = line.range(of: marker) else { return nil }
        let raw = line[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: raw),
              let host = url.host,
              host == "127.0.0.1" || host == "localhost" || host == "::1",
              let port = url.port, port > 0
        else { return nil }
        return url
    }
}

nonisolated enum VPhoneWallMachinePhase: Equatable, Sendable {
    case stopped
    case queued(position: Int)
    case booting(stage: String)
    case running(mode: RunningMode)
    case paused
    case panicked

    enum RunningMode: Equatable, Sendable {
        case wall(VPhoneWallEndpoint)
        case externalWindow
    }
}

// MARK: - Telemetry

nonisolated struct VPhoneWallTelemetry: Equatable, Sendable {
    enum FrameTransport: String, Sendable {
        case none
        case hostScreenHEVC
        case sharedMemoryUMA
    }

    var currentMemoryMB: Int?
    var targetMemoryMB: Int?
    var minMemoryMB: Int?
    var balloonSupported: Bool = false
    var currentFPS: Double = 0
    var sourceWidth: Int = 0
    var sourceHeight: Int = 0
    var transport: FrameTransport = .none
}

// MARK: - Display Priority & Stream Profile

nonisolated enum VPhoneWallDisplayPriority: Int, Comparable, Sendable {
    case suspended = 0
    case visibleIdle = 1
    case active = 2
    case focused = 3

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

nonisolated struct VPhoneWallStreamProfile: Equatable, Sendable {
    let priority: VPhoneWallDisplayPriority
    let boxWidth: Int
    let boxHeight: Int
    let fps: Int
    let bitrate: Int

    var isSuspended: Bool {
        priority == .suspended || fps <= 0
    }

    static let suspended = Self(priority: .suspended, boxWidth: 0, boxHeight: 0, fps: 0, bitrate: 0)
    static let focused = Self(priority: .focused, boxWidth: 1280, boxHeight: 2560, fps: 60, bitrate: 8_000_000)
    static let active = Self(priority: .active, boxWidth: 640, boxHeight: 1280, fps: 30, bitrate: 3_000_000)

    static func visibleIdle(cardWidthPoints: CGFloat, idleFPS: Int = 12) -> Self {
        let shortSide = max(240, min(480, Int((cardWidthPoints * 2.0).rounded())))
        let longSide = min(960, shortSide * 2)
        return Self(
            priority: .visibleIdle,
            boxWidth: shortSide,
            boxHeight: longSide,
            fps: max(1, min(30, idleFPS)),
            bitrate: 1_200_000,
        )
    }
}

// MARK: - Input

nonisolated struct VPhoneWallNormalizedPoint: Equatable, Sendable {
    let x: Double
    let y: Double

    init(x: Double, y: Double) {
        self.x = min(1, max(0, x))
        self.y = min(1, max(0, y))
    }
}

nonisolated enum VPhoneWallTouchPhase: String, Sendable {
    case down
    case move
    case up
}

nonisolated enum VPhoneWallInputEvent: Sendable {
    case touch(phase: VPhoneWallTouchPhase, point: VPhoneWallNormalizedPoint)
    case scroll(phase: String, dx: Double, dy: Double, point: VPhoneWallNormalizedPoint)
    case key(name: String)
    case typeText(String)
    case paste(String)
    case button(name: String)
}

// MARK: - Resource Guard & Batch

nonisolated struct VPhoneWallMemoryConsumer: Equatable, Sendable {
    let machine: VPhoneLaunchpadMachinePath
    let memoryMB: Int
}

nonisolated enum VPhoneWallGuardDecision: Equatable, Sendable {
    case allow(projectedMB: Int, budgetMB: Int)
    case warn(projectedMB: Int, budgetMB: Int)
    case block(projectedMB: Int, budgetMB: Int, topConsumers: [VPhoneWallMemoryConsumer])

    var isBlocked: Bool {
        if case .block = self { return true }
        return false
    }
}

nonisolated struct VPhoneWallBatchItemResult: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable {
        case pending
        case running(step: String, progress: Double?)
        case skipped(reason: String)
        case succeeded(detail: String?)
        case failed(message: String)

        var isFinished: Bool {
            switch self {
            case .skipped, .succeeded, .failed: true
            case .pending, .running: false
            }
        }
    }

    let id: VPhoneLaunchpadMachinePath
    var state: State
}

nonisolated struct VPhoneWallSyncRipple: Equatable, Sendable {
    let id: UUID
    let point: VPhoneWallNormalizedPoint
}
