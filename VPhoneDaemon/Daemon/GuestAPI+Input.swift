import CoreFoundation
import Foundation
import IcliKit
import VphonedNative

// MARK: - Buttons, Text, Gestures

extension GuestAPI {
    /// Gesture coordinates are screen points, as `device.screen` reports them.
    static func executeInput(_ m: InputMethod, _ params: [String: Any]) throws -> [String: Any] {
        switch m {
        case .inputButton:
            return try pressButton(string(params, "name"))
        case .inputKey:
            return try pressKey(string(params, "name"))
        case .inputType:
            return try executeType(params)
        case .inputPaste:
            return try pasteText(string(params, "text"))
        case .inputHumanProfile:
            let updated = try GuestHumanProfileStore.shared.update(from: params)
            applyIdleIMUFromProfile()
            return humanProfileResult(updated)
        case .inputTap:
            return try executeTap(params)
        case .inputDoubleTap:
            return try executeDoubleTap(params)
        case .inputLongPress:
            return try executeLongPress(params)
        case .inputSwipe:
            return try executeSwipe(params)
        case .inputDrag:
            return try executeDrag(params)
        case .inputTouchSequence:
            return try executeTouchSequence(params)
        }
    }

    // MARK: - Human & Native Touch Execution

    static func applyIdleIMUFromProfile() {
        let state = GuestHumanProfileStore.shared.snapshot()
        vp_hid_set_idle_imu(
            state.enabled && state.imu && state.idleIMU,
            state.baseRoll,
            state.basePitch,
            state.baseYaw,
        )
    }

    struct SemanticHumanTapOptions {
        let profile: GuestTapProfile
        let coupleIMU: Bool
        let jitterOverride: Double?
        let paceOverride: Bool?
        let seed: UInt64?
    }

    static func parseSemanticTapOptions(_ params: [String: Any]) throws -> SemanticHumanTapOptions {
        let defaults = GuestHumanProfileStore.shared.snapshot()
        let requestedProfile: GuestTapProfile
        if let raw = optionalString(params, "profile") {
            guard let parsed = GuestTapProfile(rawValue: raw) else {
                throw GuestAPIError.invalidRequest("profile must be linear or human")
            }
            requestedProfile = parsed
        } else {
            requestedProfile = defaults.enabled ? .human : .linear
        }
        let coupleIMU = try optionalBoolParam(params, "imu") ?? defaults.imu
        let jitterOverride = try optionalFiniteNumber(params, "jitter", min: 0, max: 2)
        let paceOverride = try optionalBoolParam(params, "pace")
        let seed = try optionalSeedParam(params, "seed")
        return SemanticHumanTapOptions(
            profile: requestedProfile,
            coupleIMU: coupleIMU,
            jitterOverride: jitterOverride,
            paceOverride: paceOverride,
            seed: seed,
        )
    }

    static func performSemanticHumanTap(
        x: Double,
        y: Double,
        geometry: GuestDigitizerGeometry,
        elementWidth: Double?,
        elementHeight: Double?,
        options: SemanticHumanTapOptions,
    ) throws {
        let defaults = GuestHumanProfileStore.shared.snapshot()
        try applyInterActionPacing(overrideEnabled: options.paceOverride, seed: options.seed)
        let jitter: Double
        if let explicit = options.jitterOverride {
            jitter = explicit
        } else if let w = elementWidth, let h = elementHeight, w > 0, h > 0 {
            jitter = min(defaults.jitter, max(0.25, min(w, h) / 24.0))
        } else {
            jitter = defaults.jitter
        }
        let samples = GuestHumanInput.generateTap(
            at: GuestHumanInput.Point(x: x, y: y),
            bounds: geometry.bounds,
            handedness: defaults.handedness,
            sampleHz: defaults.sampleHz,
            jitterScale: jitter,
            coupleIMU: options.coupleIMU,
            seed: options.seed,
        )
        let native = mapToNativeSamples(samples, geometry: geometry, normalizedInput: false)
        try playNativeSamples(native, coupleIMU: options.coupleIMU)
        GuestHumanProfileStore.shared.markActionCompleted(nowUptime: ProcessInfo.processInfo.systemUptime)
    }

    static func humanProfileResult(_ state: GuestHumanProfileState) -> [String: Any] {
        [
            "base_pitch": state.basePitch,
            "base_roll": state.baseRoll,
            "base_yaw": state.baseYaw,
            "enabled": state.enabled,
            "handedness": state.handedness.rawValue,
            "idle_imu": state.idleIMU,
            "imu": state.imu,
            "jitter": state.jitter,
            "max_interval_ms": state.maxIntervalMs,
            "min_interval_ms": state.minIntervalMs,
            "pacing": state.pacing,
            "pause_probability": state.pauseProbability,
            "sample_hz": state.sampleHz,
            "swipe_profile": state.swipeProfile.rawValue,
        ]
    }

    static func humanTapResult(x: Double, y: Double) -> [String: Any] {
        ["x": x, "y": y]
    }

    static func humanLongPressResult(seconds: Double, x: Double, y: Double) -> [String: Any] {
        ["seconds": seconds, "x": x, "y": y]
    }

    static func humanTypeResult(method: String, sent: Int) -> [String: Any] {
        ["method": method, "sent": sent]
    }

    static func humanSwipeResult(from: [Double], to: [Double]) -> [String: Any] {
        ["from": from, "to": to]
    }

    static func nativeTouchSequenceResult(durationMs: Int, events: Int, fingerDown: Bool, normalized: Bool) -> [String: Any] {
        [
            "duration_ms": durationMs,
            "events": events,
            "finger_down": fingerDown,
            "normalized": normalized,
        ]
    }

    private static func executeType(_ params: [String: Any]) throws -> [String: Any] {
        let text = try string(params, "text")
        let hasExplicitDelay = params["delay_ms"] != nil
        let delayMS = number(params, "delay_ms", default: 30)
        let defaults = GuestHumanProfileStore.shared.snapshot()

        let requestedProfile: GuestTapProfile
        if let raw = optionalString(params, "profile") {
            guard let parsed = GuestTapProfile(rawValue: raw) else {
                throw GuestAPIError.invalidRequest("profile must be linear or human")
            }
            requestedProfile = parsed
        } else {
            requestedProfile = defaults.enabled ? .human : .linear
        }

        let coupleIMU = try optionalBoolParam(params, "imu") ?? defaults.imu
        let jitter = try optionalFiniteNumber(params, "jitter", min: 0, max: 2) ?? defaults.jitter
        let paceOverride = try optionalBoolParam(params, "pace")
        let seed = try optionalSeedParam(params, "seed")

        if requestedProfile == .linear {
            return try typeText(text, delayMS: delayMS)
        }

        let utf8Count = text.utf8.count
        guard utf8Count >= 1, utf8Count <= 65_536 else {
            throw GuestAPIError.invalidRequest("text must be 1 to 65536 bytes")
        }
        if hasExplicitDelay {
            guard delayMS.isFinite, (0.0 ... 1000.0).contains(delayMS) else {
                throw GuestAPIError.invalidRequest("delay_ms must be between 0 and 1000")
            }
        }
        try applyInterActionPacing(overrideEnabled: paceOverride, seed: seed)

        let plan = GuestHumanInput.generateTypingPlan(
            for: text,
            baseDelayMs: hasExplicitDelay ? delayMS : nil,
            jitterScale: jitter,
            coupleIMU: coupleIMU,
            seed: seed,
        )
        var totalSent = 0
        var lastMethod = "hid"
        for step in plan {
            if coupleIMU && step.hasIMU {
                let pulse = [VPTouchSample(
                    phase: -1, x: 0.5, y: 0.75, offset_ms: 0.0,
                    major_radius: 0, minor_radius: 0, pressure: 0, quality: 0, density: 0, irregularity: 0, twist: 0,
                    edge: 0, has_imu: true,
                    roll_delta: step.rollDelta, pitch_delta: step.pitchDelta, yaw_delta: step.yawDelta,
                    gyro_x: step.gyroX, gyro_y: step.gyroY, gyro_z: step.gyroZ,
                    accel_x: step.accelX, accel_y: step.accelY, accel_z: step.accelZ,
                )]
                pulse.withUnsafeBufferPointer { buf in
                    _ = vp_hid_play_touch_samples(buf.baseAddress, buf.count, true)
                }
            }
            let reply = try typeText(step.character, delayMS: 0)
            if let method = reply["method"] as? String { lastMethod = method }
            totalSent += (reply["sent"] as? NSNumber)?.intValue ?? step.character.count
            if step.delayAfterMs > 0.5 {
                Thread.sleep(forTimeInterval: min(2.0, step.delayAfterMs / 1000.0))
            }
        }
        GuestHumanProfileStore.shared.markActionCompleted(nowUptime: ProcessInfo.processInfo.systemUptime)
        return humanTypeResult(method: lastMethod, sent: totalSent)
    }

    private static func executeDoubleTap(_ params: [String: Any]) throws -> [String: Any] {
        let x = try requiredNumber(params, "x")
        let y = try requiredNumber(params, "y")
        let hasExplicitInterval = params["interval"] != nil
        let interval = number(params, "interval", default: 0.1)
        let normalized = bool(params, "normalized", default: false)
        let defaults = GuestHumanProfileStore.shared.snapshot()

        let requestedProfile: GuestTapProfile
        if let raw = optionalString(params, "profile") {
            guard let parsed = GuestTapProfile(rawValue: raw) else {
                throw GuestAPIError.invalidRequest("profile must be linear or human")
            }
            requestedProfile = parsed
        } else {
            requestedProfile = defaults.enabled ? .human : .linear
        }

        let coupleIMU = try optionalBoolParam(params, "imu") ?? defaults.imu
        let jitter = try optionalFiniteNumber(params, "jitter", min: 0, max: 2) ?? defaults.jitter
        let paceOverride = try optionalBoolParam(params, "pace")
        let seed = try optionalSeedParam(params, "seed")

        if requestedProfile == .linear && !normalized {
            return try withActivePointGeometry { try doubleTap(x: x, y: y, interval: interval) }
        }
        if hasExplicitInterval {
            guard interval.isFinite, interval > 0, interval <= 1.0 else {
                throw GuestAPIError.invalidRequest("interval must be above 0 and at most 1")
            }
        }
        try applyInterActionPacing(overrideEnabled: paceOverride, seed: seed)

        if requestedProfile == .linear {
            guard (0.0 ... 1.0).contains(x), (0.0 ... 1.0).contains(y) else {
                throw GuestAPIError.invalidRequest("normalized coordinates must be between 0 and 1")
            }
            let gap = max(20.0, interval * 1000.0)
            let rawSamples = [
                makeVPTouchSample(phase: 0, x: x, y: y, offsetMs: 0),
                makeVPTouchSample(phase: 3, x: x, y: y, offsetMs: 50),
                makeVPTouchSample(phase: 0, x: x, y: y, offsetMs: 50 + gap),
                makeVPTouchSample(phase: 3, x: x, y: y, offsetMs: 100 + gap),
            ]
            try playNativeSamples(rawSamples, coupleIMU: false)
            GuestHumanProfileStore.shared.markActionCompleted(nowUptime: ProcessInfo.processInfo.systemUptime)
            return humanTapResult(x: x, y: y)
        }

        let geom = try resolveHumanDigitizerGeometry(normalized: normalized)
        let target: GuestHumanInput.Point
        let bounds: GuestHumanInput.Bounds
        if normalized {
            guard (0.0 ... 1.0).contains(x), (0.0 ... 1.0).contains(y) else {
                throw GuestAPIError.invalidRequest("normalized coordinates must be between 0 and 1")
            }
            bounds = geom.referenceBounds
            target = GuestHumanInput.Point(x: x * bounds.width, y: y * bounds.height)
        } else {
            bounds = geom.bounds
            guard x >= 0, y >= 0, x < bounds.width, y < bounds.height else {
                throw GuestAPIError.invalidRequest("point outside reported screen")
            }
            target = GuestHumanInput.Point(x: x, y: y)
        }

        let samples = GuestHumanInput.generateDoubleTap(
            at: target,
            bounds: bounds,
            intervalSeconds: hasExplicitInterval ? interval : nil,
            handedness: defaults.handedness,
            sampleHz: defaults.sampleHz,
            jitterScale: jitter,
            coupleIMU: coupleIMU,
            seed: seed,
        )
        let native = mapToNativeSamples(samples, geometry: geom, normalizedInput: normalized)
        try playNativeSamples(native, coupleIMU: coupleIMU)
        GuestHumanProfileStore.shared.markActionCompleted(nowUptime: ProcessInfo.processInfo.systemUptime)
        return humanTapResult(x: x, y: y)
    }

    private static func executeLongPress(_ params: [String: Any]) throws -> [String: Any] {
        let x = try requiredNumber(params, "x")
        let y = try requiredNumber(params, "y")
        let seconds = number(params, "seconds", default: 1.0)
        let normalized = bool(params, "normalized", default: false)
        let defaults = GuestHumanProfileStore.shared.snapshot()

        let requestedProfile: GuestTapProfile
        if let raw = optionalString(params, "profile") {
            guard let parsed = GuestTapProfile(rawValue: raw) else {
                throw GuestAPIError.invalidRequest("profile must be linear or human")
            }
            requestedProfile = parsed
        } else {
            requestedProfile = defaults.enabled ? .human : .linear
        }

        let coupleIMU = try optionalBoolParam(params, "imu") ?? defaults.imu
        let jitter = try optionalFiniteNumber(params, "jitter", min: 0, max: 2) ?? defaults.jitter
        let paceOverride = try optionalBoolParam(params, "pace")
        let seed = try optionalSeedParam(params, "seed")

        if requestedProfile == .linear && !normalized {
            return try withActivePointGeometry { try longPress(x: x, y: y, seconds: seconds) }
        }
        guard seconds.isFinite, seconds > 0, seconds <= 60.0 else {
            throw GuestAPIError.invalidRequest("seconds must be above 0 and at most 60")
        }
        try applyInterActionPacing(overrideEnabled: paceOverride, seed: seed)

        if requestedProfile == .linear {
            guard (0.0 ... 1.0).contains(x), (0.0 ... 1.0).contains(y) else {
                throw GuestAPIError.invalidRequest("normalized coordinates must be between 0 and 1")
            }
            let rawSamples = [
                makeVPTouchSample(phase: 0, x: x, y: y, offsetMs: 0),
                makeVPTouchSample(phase: 3, x: x, y: y, offsetMs: seconds * 1000.0),
            ]
            try playNativeSamples(rawSamples, coupleIMU: false)
            GuestHumanProfileStore.shared.markActionCompleted(nowUptime: ProcessInfo.processInfo.systemUptime)
            return humanLongPressResult(seconds: seconds, x: x, y: y)
        }

        let geom = try resolveHumanDigitizerGeometry(normalized: normalized)
        let target: GuestHumanInput.Point
        let bounds: GuestHumanInput.Bounds
        if normalized {
            guard (0.0 ... 1.0).contains(x), (0.0 ... 1.0).contains(y) else {
                throw GuestAPIError.invalidRequest("normalized coordinates must be between 0 and 1")
            }
            bounds = geom.referenceBounds
            target = GuestHumanInput.Point(x: x * bounds.width, y: y * bounds.height)
        } else {
            bounds = geom.bounds
            guard x >= 0, y >= 0, x < bounds.width, y < bounds.height else {
                throw GuestAPIError.invalidRequest("point outside reported screen")
            }
            target = GuestHumanInput.Point(x: x, y: y)
        }

        let samples = GuestHumanInput.generateLongPress(
            at: target,
            bounds: bounds,
            seconds: seconds,
            handedness: defaults.handedness,
            sampleHz: defaults.sampleHz,
            jitterScale: jitter,
            coupleIMU: coupleIMU,
            seed: seed,
        )
        let native = mapToNativeSamples(samples, geometry: geom, normalizedInput: normalized)
        try playNativeSamples(native, coupleIMU: coupleIMU)
        GuestHumanProfileStore.shared.markActionCompleted(nowUptime: ProcessInfo.processInfo.systemUptime)
        return humanLongPressResult(seconds: seconds, x: x, y: y)
    }

    private static func executeTap(_ params: [String: Any]) throws -> [String: Any] {
        let x = try requiredNumber(params, "x")
        let y = try requiredNumber(params, "y")
        let normalized = bool(params, "normalized", default: false)
        let defaults = GuestHumanProfileStore.shared.snapshot()

        let requestedProfile: GuestTapProfile
        if let raw = optionalString(params, "profile") {
            guard let parsed = GuestTapProfile(rawValue: raw) else {
                throw GuestAPIError.invalidRequest("profile must be linear or human")
            }
            requestedProfile = parsed
        } else {
            requestedProfile = defaults.enabled ? .human : .linear
        }

        let holdOverride = try optionalFiniteNumber(params, "hold_ms", min: 15, max: 5000)
        let coupleIMU = try optionalBoolParam(params, "imu") ?? defaults.imu
        let jitter = try optionalFiniteNumber(params, "jitter", min: 0, max: 2) ?? defaults.jitter
        let paceOverride = try optionalBoolParam(params, "pace")
        let seed = try optionalSeedParam(params, "seed")

        if requestedProfile == .linear && !normalized {
            return try withActivePointGeometry { try tap(x: x, y: y) }
        }

        try applyInterActionPacing(overrideEnabled: paceOverride, seed: seed)

        if requestedProfile == .linear {
            guard (0.0 ... 1.0).contains(x), (0.0 ... 1.0).contains(y) else {
                throw GuestAPIError.invalidRequest("normalized coordinates must be between 0 and 1")
            }
            let hold = holdOverride ?? 80.0
            let rawSamples = [
                makeVPTouchSample(phase: 0, x: x, y: y, offsetMs: 0),
                makeVPTouchSample(phase: 3, x: x, y: y, offsetMs: hold),
            ]
            try playNativeSamples(rawSamples, coupleIMU: false)
            GuestHumanProfileStore.shared.markActionCompleted(nowUptime: ProcessInfo.processInfo.systemUptime)
            return humanTapResult(x: x, y: y)
        }

        let geom = try resolveHumanDigitizerGeometry(normalized: normalized)
        let target: GuestHumanInput.Point
        let bounds: GuestHumanInput.Bounds
        if normalized {
            guard (0.0 ... 1.0).contains(x), (0.0 ... 1.0).contains(y) else {
                throw GuestAPIError.invalidRequest("normalized coordinates must be between 0 and 1")
            }
            bounds = geom.referenceBounds
            target = GuestHumanInput.Point(x: x * bounds.width, y: y * bounds.height)
        } else {
            bounds = geom.bounds
            guard x >= 0, y >= 0, x < bounds.width, y < bounds.height else {
                throw GuestAPIError.invalidRequest("point outside reported screen")
            }
            target = GuestHumanInput.Point(x: x, y: y)
        }

        let samples = GuestHumanInput.generateTap(
            at: target,
            bounds: bounds,
            holdMs: holdOverride,
            handedness: defaults.handedness,
            sampleHz: defaults.sampleHz,
            jitterScale: jitter,
            coupleIMU: coupleIMU,
            seed: seed,
        )
        let native = mapToNativeSamples(samples, geometry: geom, normalizedInput: normalized)
        try playNativeSamples(native, coupleIMU: coupleIMU)
        GuestHumanProfileStore.shared.markActionCompleted(nowUptime: ProcessInfo.processInfo.systemUptime)
        return humanTapResult(x: x, y: y)
    }

    private static func executeSwipe(_ params: [String: Any]) throws -> [String: Any] {
        guard let from = params["from"] as? [NSNumber], from.count == 2,
              let to = params["to"] as? [NSNumber], to.count == 2
        else {
            throw GuestAPIError.invalidRequest("from and to must be [x, y] pairs")
        }
        let x1 = from[0].doubleValue, y1 = from[1].doubleValue
        let x2 = to[0].doubleValue, y2 = to[1].doubleValue
        guard x1.isFinite, y1.isFinite, x2.isFinite, y2.isFinite else {
            throw GuestAPIError.invalidRequest("from and to coordinates must be finite numbers")
        }

        let normalized = bool(params, "normalized", default: false)
        let defaults = GuestHumanProfileStore.shared.snapshot()

        let requestedProfile: GuestSwipeProfile
        if let raw = optionalString(params, "profile") {
            guard let parsed = GuestSwipeProfile(rawValue: raw) else {
                throw GuestAPIError.invalidRequest("profile must be linear, human, flick or drag")
            }
            requestedProfile = parsed
        } else {
            requestedProfile = defaults.enabled ? defaults.swipeProfile : .linear
        }

        let hasExplicitSeconds = params["seconds"] != nil
        let seconds = number(params, "seconds", default: 0.3)
        let steps = (params["steps"] as? NSNumber)?.intValue ?? 20
        let handedness: GuestHandedness
        if let raw = optionalString(params, "handedness") {
            guard let parsed = GuestHandedness(rawValue: raw) else {
                throw GuestAPIError.invalidRequest("handedness must be right or left")
            }
            handedness = parsed
        } else {
            handedness = defaults.handedness
        }

        let sampleHz: Int
        if let rawHz = params["sample_hz"] {
            guard let hzNum = rawHz as? NSNumber, CFGetTypeID(hzNum) != CFBooleanGetTypeID(),
                  let hz = Int(exactly: hzNum.doubleValue), hz == 60 || hz == 120
            else {
                throw GuestAPIError.invalidRequest("sample_hz must be 60 or 120")
            }
            sampleHz = hz
        } else {
            sampleHz = defaults.sampleHz
        }

        let coupleIMU = try optionalBoolParam(params, "imu") ?? defaults.imu
        let jitter = try optionalFiniteNumber(params, "jitter", min: 0, max: 2) ?? defaults.jitter
        let edge: Int32
        if let rawEdge = params["edge"] {
            guard let edgeNum = rawEdge as? NSNumber, CFGetTypeID(edgeNum) != CFBooleanGetTypeID(),
                  let value = Int(exactly: edgeNum.doubleValue), (0 ... 15).contains(value)
            else {
                throw GuestAPIError.invalidRequest("edge must be an integer between 0 and 15")
            }
            edge = Int32(value)
        } else {
            edge = 0
        }
        let paceOverride = try optionalBoolParam(params, "pace")
        let seed = try optionalSeedParam(params, "seed")

        if requestedProfile == .linear && !normalized && edge == 0 {
            return try withActivePointGeometry { try swipe(x1: x1, y1: y1, x2: x2, y2: y2, seconds: seconds, steps: steps) }
        }

        if hasExplicitSeconds {
            guard seconds.isFinite, seconds > 0, seconds <= 60 else {
                throw GuestAPIError.invalidRequest("seconds must be above 0 and at most 60")
            }
        }
        try applyInterActionPacing(overrideEnabled: paceOverride, seed: seed)

        if requestedProfile == .linear {
            let geom = try resolveHumanDigitizerGeometry(normalized: normalized)
            let startNorm: (x: Double, y: Double)
            let endNorm: (x: Double, y: Double)
            if normalized {
                guard (0.0 ... 1.0).contains(x1), (0.0 ... 1.0).contains(y1),
                      (0.0 ... 1.0).contains(x2), (0.0 ... 1.0).contains(y2)
                else {
                    throw GuestAPIError.invalidRequest("normalized coordinates must be between 0 and 1")
                }
                startNorm = (x1, y1)
                endNorm = (x2, y2)
            } else {
                guard x1 >= 0, y1 >= 0, x1 < geom.width, y1 < geom.height,
                      x2 >= 0, y2 >= 0, x2 < geom.width, y2 < geom.height
                else {
                    throw GuestAPIError.invalidRequest("point outside reported screen")
                }
                startNorm = geom.toNormalized(GuestHumanInput.Point(x: x1, y: y1))
                endNorm = geom.toNormalized(GuestHumanInput.Point(x: x2, y: y2))
            }
            let clampedSteps = max(1, min(2000, steps))
            let totalMs = max(16.0, seconds * 1000.0)
            var native: [VPTouchSample] = [
                makeVPTouchSample(phase: 0, x: startNorm.x, y: startNorm.y, offsetMs: 0, edge: edge),
            ]
            for i in 1 ... clampedSteps {
                let t = Double(i) / Double(clampedSteps)
                let nx = startNorm.x + (endNorm.x - startNorm.x) * t
                let ny = startNorm.y + (endNorm.y - startNorm.y) * t
                native.append(makeVPTouchSample(
                    phase: i == clampedSteps ? 3 : 1,
                    x: nx, y: ny,
                    offsetMs: totalMs * t,
                    edge: edge,
                ))
            }
            try playNativeSamples(native, coupleIMU: false)
            GuestHumanProfileStore.shared.markActionCompleted(nowUptime: ProcessInfo.processInfo.systemUptime)
            return humanSwipeResult(from: [x1, y1], to: [x2, y2])
        }

        let geom = try resolveHumanDigitizerGeometry(normalized: normalized)
        let startPt: GuestHumanInput.Point
        let endPt: GuestHumanInput.Point
        let bounds: GuestHumanInput.Bounds
        if normalized {
            guard (0.0 ... 1.0).contains(x1), (0.0 ... 1.0).contains(y1),
                  (0.0 ... 1.0).contains(x2), (0.0 ... 1.0).contains(y2)
            else {
                throw GuestAPIError.invalidRequest("normalized coordinates must be between 0 and 1")
            }
            bounds = geom.referenceBounds
            startPt = GuestHumanInput.Point(x: x1 * bounds.width, y: y1 * bounds.height)
            endPt = GuestHumanInput.Point(x: x2 * bounds.width, y: y2 * bounds.height)
        } else {
            bounds = geom.bounds
            guard x1 >= 0, y1 >= 0, x1 < bounds.width, y1 < bounds.height,
                  x2 >= 0, y2 >= 0, x2 < bounds.width, y2 < bounds.height
            else {
                throw GuestAPIError.invalidRequest("point outside reported screen")
            }
            startPt = GuestHumanInput.Point(x: x1, y: y1)
            endPt = GuestHumanInput.Point(x: x2, y: y2)
        }

        let samples = GuestHumanInput.generateSwipe(
            from: startPt,
            to: endPt,
            bounds: bounds,
            profile: requestedProfile,
            durationSeconds: hasExplicitSeconds ? seconds : nil,
            handedness: handedness,
            sampleHz: sampleHz,
            jitterScale: jitter,
            edge: edge,
            coupleIMU: coupleIMU,
            seed: seed,
        )
        let native = mapToNativeSamples(samples, geometry: geom, normalizedInput: normalized)
        try playNativeSamples(native, coupleIMU: coupleIMU)
        GuestHumanProfileStore.shared.markActionCompleted(nowUptime: ProcessInfo.processInfo.systemUptime)
        return humanSwipeResult(from: [x1, y1], to: [x2, y2])
    }

    private static func executeDrag(_ params: [String: Any]) throws -> [String: Any] {
        guard let rows = params["points"] as? [[NSNumber]], rows.count >= 2, rows.count <= 1000,
              rows.allSatisfy({ $0.count == 2 })
        else {
            throw GuestAPIError.invalidRequest("points must be at least two [x, y] pairs")
        }
        let points = rows.map { ($0[0].doubleValue, $0[1].doubleValue) }
        guard points.allSatisfy({ $0.0.isFinite && $0.1.isFinite }) else {
            throw GuestAPIError.invalidRequest("points must contain finite coordinates")
        }
        let seconds = number(params, "seconds", default: 0.5)
        let hold = number(params, "hold", default: 0.5)
        let steps = (params["steps"] as? NSNumber)?.intValue ?? 20
        let defaults = GuestHumanProfileStore.shared.snapshot()

        let requestedProfile: GuestTapProfile
        if let raw = optionalString(params, "profile") {
            guard let parsed = GuestTapProfile(rawValue: raw) else {
                throw GuestAPIError.invalidRequest("profile must be linear or human")
            }
            requestedProfile = parsed
        } else {
            requestedProfile = defaults.enabled ? .human : .linear
        }

        let handedness: GuestHandedness
        if let raw = optionalString(params, "handedness") {
            guard let parsed = GuestHandedness(rawValue: raw) else {
                throw GuestAPIError.invalidRequest("handedness must be right or left")
            }
            handedness = parsed
        } else {
            handedness = defaults.handedness
        }

        let sampleHz: Int
        if let rawHz = params["sample_hz"] {
            guard let hzNum = rawHz as? NSNumber, CFGetTypeID(hzNum) != CFBooleanGetTypeID(),
                  let hz = Int(exactly: hzNum.doubleValue), hz == 60 || hz == 120
            else {
                throw GuestAPIError.invalidRequest("sample_hz must be 60 or 120")
            }
            sampleHz = hz
        } else {
            sampleHz = defaults.sampleHz
        }

        let coupleIMU = try optionalBoolParam(params, "imu") ?? defaults.imu
        let jitter = try optionalFiniteNumber(params, "jitter", min: 0, max: 2) ?? defaults.jitter
        let paceOverride = try optionalBoolParam(params, "pace")
        let seed = try optionalSeedParam(params, "seed")

        if requestedProfile == .linear {
            _ = try withActivePointGeometry { try drag(points: points, seconds: seconds, hold: hold, steps: steps) }
            // `points` is the name of this count before `count`; kept for older clients.
            return ["count": rows.count, "points": rows.count]
        }

        guard seconds.isFinite, seconds > 0, seconds <= 60 else {
            throw GuestAPIError.invalidRequest("seconds must be above 0 and at most 60")
        }
        guard hold.isFinite, hold >= 0, hold <= 60 else {
            throw GuestAPIError.invalidRequest("hold must be between 0 and 60")
        }
        try applyInterActionPacing(overrideEnabled: paceOverride, seed: seed)

        let geom = try resolveHumanDigitizerGeometry(normalized: false)
        for (px, py) in points {
            guard px >= 0, py >= 0, px < geom.width, py < geom.height else {
                throw GuestAPIError.invalidRequest("point outside reported screen")
            }
        }
        let samples = GuestHumanInput.generateDrag(
            points: points.map { GuestHumanInput.Point(x: $0.0, y: $0.1) },
            bounds: geom.bounds,
            seconds: seconds,
            holdSeconds: hold,
            handedness: handedness,
            sampleHz: sampleHz,
            jitterScale: jitter,
            coupleIMU: coupleIMU,
            seed: seed,
        )
        let native = mapToNativeSamples(samples, geometry: geom, normalizedInput: false)
        try playNativeSamples(native, coupleIMU: coupleIMU)
        GuestHumanProfileStore.shared.markActionCompleted(nowUptime: ProcessInfo.processInfo.systemUptime)
        return ["count": rows.count, "points": rows.count]
    }

    private static func executeTouchSequence(_ params: [String: Any]) throws -> [String: Any] {
        guard let events = params["events"] as? [[String: Any]] else {
            throw GuestAPIError.invalidRequest("events must be an array of {phase, x, y, delay_ms}")
        }
        let normalized = bool(params, "normalized", default: true)
        let forceNative = bool(params, "native", default: false)
        let coupleIMU = bool(params, "imu", default: false)
        let hasRichEventFields = events.contains { row in
            row["major_radius"] != nil || row["minor_radius"] != nil ||
                row["pressure"] != nil || row["quality"] != nil ||
                row["density"] != nil || row["irregularity"] != nil ||
                row["twist"] != nil || row["edge"] != nil ||
                row["roll_delta"] != nil || row["pitch_delta"] != nil ||
                row["gyro_x"] != nil || row["accel_x"] != nil
        }

        if !forceNative && !hasRichEventFields {
            let json = try String(decoding: JSONSerialization.data(withJSONObject: events), as: UTF8.self)
            let parsed = try TouchEvent.list(fromJSON: json)
            if normalized { return try touchSequence(parsed, normalized: true) }
            return try withActivePointGeometry { try touchSequence(parsed, normalized: false) }
        }

        guard !events.isEmpty, events.count <= 10_000 else {
            throw GuestAPIError.invalidRequest("events must contain 1 to 10000 items")
        }

        let geom: GuestDigitizerGeometry? = normalized ? nil : try resolveHumanDigitizerGeometry(normalized: false)
        var native: [VPTouchSample] = []
        native.reserveCapacity(events.count)
        var elapsedMs = 0.0
        var fingerDown = false

        for row in events {
            guard let phaseStr = row["phase"] as? String,
                  let phase = TouchPhase(rawValue: phaseStr)
            else {
                throw GuestAPIError.invalidRequest("each event requires phase: down, move or up")
            }
            guard let xNum = row["x"] as? NSNumber, CFGetTypeID(xNum) != CFBooleanGetTypeID(),
                  let yNum = row["y"] as? NSNumber, CFGetTypeID(yNum) != CFBooleanGetTypeID(),
                  xNum.doubleValue.isFinite, yNum.doubleValue.isFinite
            else {
                throw GuestAPIError.invalidRequest("each event requires numeric x and y")
            }
            let delayMs = (row["delay_ms"] as? NSNumber)?.doubleValue ?? 0.0
            guard delayMs.isFinite, (0.0 ... 60_000.0).contains(delayMs) else {
                throw GuestAPIError.invalidRequest("delay_ms must be between 0 and 60000")
            }
            let eventOffsetMs = elapsedMs
            elapsedMs += delayMs
            guard elapsedMs <= 300_000.0 else {
                throw GuestAPIError.invalidRequest("total touch_sequence duration must not exceed 300000 ms")
            }

            let rawX = xNum.doubleValue
            let rawY = yNum.doubleValue
            let norm: (x: Double, y: Double)
            if let geom {
                guard rawX >= 0, rawY >= 0, rawX < geom.width, rawY < geom.height else {
                    throw GuestAPIError.invalidRequest("point outside reported screen")
                }
                norm = geom.toNormalized(GuestHumanInput.Point(x: rawX, y: rawY))
            } else {
                guard (0.0 ... 1.0).contains(rawX), (0.0 ... 1.0).contains(rawY) else {
                    throw GuestAPIError.invalidRequest("normalized coordinates must be between 0 and 1")
                }
                norm = (rawX, rawY)
            }

            let phaseCode: Int32 = switch phase {
            case .down: 0
            case .move: 1
            case .up: 3
            }
            fingerDown = phase != .up

            let hasIMU = row["roll_delta"] != nil || row["pitch_delta"] != nil || row["yaw_delta"] != nil ||
                row["gyro_x"] != nil || row["gyro_y"] != nil || row["gyro_z"] != nil ||
                row["accel_x"] != nil || row["accel_y"] != nil || row["accel_z"] != nil

            native.append(VPTouchSample(
                phase: phaseCode,
                x: norm.x,
                y: norm.y,
                offset_ms: eventOffsetMs,
                major_radius: (row["major_radius"] as? NSNumber)?.doubleValue ?? 0.0,
                minor_radius: (row["minor_radius"] as? NSNumber)?.doubleValue ?? 0.0,
                pressure: (row["pressure"] as? NSNumber)?.doubleValue ?? 0.0,
                quality: (row["quality"] as? NSNumber)?.doubleValue ?? 0.0,
                density: (row["density"] as? NSNumber)?.doubleValue ?? 0.0,
                irregularity: (row["irregularity"] as? NSNumber)?.doubleValue ?? 0.0,
                twist: (row["twist"] as? NSNumber)?.doubleValue ?? 0.0,
                edge: Int32((row["edge"] as? NSNumber)?.intValue ?? 0),
                has_imu: hasIMU,
                roll_delta: (row["roll_delta"] as? NSNumber)?.doubleValue ?? 0.0,
                pitch_delta: (row["pitch_delta"] as? NSNumber)?.doubleValue ?? 0.0,
                yaw_delta: (row["yaw_delta"] as? NSNumber)?.doubleValue ?? 0.0,
                gyro_x: (row["gyro_x"] as? NSNumber)?.doubleValue ?? 0.0,
                gyro_y: (row["gyro_y"] as? NSNumber)?.doubleValue ?? 0.0,
                gyro_z: (row["gyro_z"] as? NSNumber)?.doubleValue ?? 0.0,
                accel_x: (row["accel_x"] as? NSNumber)?.doubleValue ?? 0.0,
                accel_y: (row["accel_y"] as? NSNumber)?.doubleValue ?? 0.0,
                accel_z: (row["accel_z"] as? NSNumber)?.doubleValue ?? 0.0,
            ))
        }

        let eventCount = native.count
        if let last = native.last, elapsedMs > last.offset_ms {
            native.append(makeVPTouchSample(phase: -1, x: last.x, y: last.y, offsetMs: elapsedMs))
        }

        try playNativeSamples(native, coupleIMU: coupleIMU)
        GuestHumanProfileStore.shared.markActionCompleted(nowUptime: ProcessInfo.processInfo.systemUptime)
        return nativeTouchSequenceResult(
            durationMs: Int(elapsedMs.rounded()),
            events: eventCount,
            fingerDown: fingerDown,
            normalized: normalized,
        )
    }

    private static func resolveHumanDigitizerGeometry(normalized: Bool) throws -> GuestDigitizerGeometry {
        #if !os(tvOS)
        if let layoutGeometry = try? GuestPointGeometry.geometry(from: vp_display_layout()) {
            return GuestDigitizerGeometry(
                width: layoutGeometry.width,
                height: layoutGeometry.height,
                referenceWidth: layoutGeometry.referenceWidth,
                referenceHeight: layoutGeometry.referenceHeight,
                orientation: Int(layoutGeometry.orientation),
            )
        }
        #endif
        if !normalized {
            // Re-run `GuestPointGeometry` to surface strict geometry validation errors when not normalized.
            #if !os(tvOS)
            if let layoutGeometry = try GuestPointGeometry.geometry(from: vp_display_layout()) {
                return GuestDigitizerGeometry(
                    width: layoutGeometry.width,
                    height: layoutGeometry.height,
                    referenceWidth: layoutGeometry.referenceWidth,
                    referenceHeight: layoutGeometry.referenceHeight,
                    orientation: Int(layoutGeometry.orientation),
                )
            }
            #endif
        }
        let info = screenInfo()
        let w = (info["width"] as? NSNumber)?.doubleValue ?? 393.0
        let h = (info["height"] as? NSNumber)?.doubleValue ?? 852.0
        let orientation = (info["orientation"] as? NSNumber)?.intValue ?? 0
        let sideways = orientation == 90 || orientation == 270
        return GuestDigitizerGeometry(
            width: w,
            height: h,
            referenceWidth: sideways ? h : w,
            referenceHeight: sideways ? w : h,
            orientation: orientation,
        )
    }

    private static func mapToNativeSamples(
        _ samples: [GuestTouchSample],
        geometry: GuestDigitizerGeometry,
        normalizedInput: Bool,
    ) -> [VPTouchSample] {
        let refW = max(1.0, geometry.referenceWidth)
        let refH = max(1.0, geometry.referenceHeight)
        return samples.map { s in
            let norm: (x: Double, y: Double)
            if normalizedInput {
                norm = (max(0.0, min(1.0, s.x / refW)), max(0.0, min(1.0, s.y / refH)))
            } else {
                norm = geometry.toNormalized(GuestHumanInput.Point(x: s.x, y: s.y))
            }
            return VPTouchSample(
                phase: s.phase,
                x: norm.x,
                y: norm.y,
                offset_ms: s.offsetMs,
                major_radius: s.majorRadius,
                minor_radius: s.minorRadius,
                pressure: s.pressure,
                quality: s.quality,
                density: s.density,
                irregularity: s.irregularity,
                twist: s.twist,
                edge: s.edge,
                has_imu: s.hasIMU,
                roll_delta: s.rollDelta,
                pitch_delta: s.pitchDelta,
                yaw_delta: s.yawDelta,
                gyro_x: s.gyroX,
                gyro_y: s.gyroY,
                gyro_z: s.gyroZ,
                accel_x: s.accelX,
                accel_y: s.accelY,
                accel_z: s.accelZ,
            )
        }
    }

    private static func makeVPTouchSample(
        phase: Int32,
        x: Double,
        y: Double,
        offsetMs: Double,
        edge: Int32 = 0,
    ) -> VPTouchSample {
        VPTouchSample(
            phase: phase,
            x: x,
            y: y,
            offset_ms: offsetMs,
            major_radius: 0, minor_radius: 0, pressure: 0, quality: 0, density: 0, irregularity: 0, twist: 0,
            edge: edge,
            has_imu: false,
            roll_delta: 0, pitch_delta: 0, yaw_delta: 0,
            gyro_x: 0, gyro_y: 0, gyro_z: 0,
            accel_x: 0, accel_y: 0, accel_z: 0,
        )
    }

    private static func playNativeSamples(_ samples: [VPTouchSample], coupleIMU: Bool) throws {
        let played = samples.withUnsafeBufferPointer { buffer in
            vp_hid_play_touch_samples(buffer.baseAddress, buffer.count, coupleIMU)
        }
        guard played else {
            throw GuestAPIError.unavailable("Native HID touch playback is unavailable on this guest")
        }
    }

    private static func applyInterActionPacing(overrideEnabled: Bool?, seed: UInt64?) throws {
        var rng = GuestSplitMix64(seed: seed.map { $0 ^ 0xA5A5_5A5A_1234_5678 })
        let delayMs = GuestHumanProfileStore.shared.computePacingDelayMs(
            nowUptime: ProcessInfo.processInfo.systemUptime,
            overrideEnabled: overrideEnabled,
            rng: &rng,
        )
        if delayMs > 0.5 {
            Thread.sleep(forTimeInterval: min(15.0, delayMs / 1000.0))
        }
    }

    private static func optionalBoolParam(_ params: [String: Any], _ key: String) throws -> Bool? {
        guard let raw = params[key] else { return nil }
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw GuestAPIError.invalidRequest("\(key) must be a boolean")
        }
        return number.boolValue
    }

    private static func optionalFiniteNumber(
        _ params: [String: Any],
        _ key: String,
        min lower: Double,
        max upper: Double,
    ) throws -> Double? {
        guard let raw = params[key] else { return nil }
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, (lower ... upper).contains(number.doubleValue)
        else {
            throw GuestAPIError.invalidRequest("\(key) must be a number between \(lower) and \(upper)")
        }
        return number.doubleValue
    }

    private static func optionalSeedParam(_ params: [String: Any], _ key: String) throws -> UInt64? {
        guard let raw = params[key] else { return nil }
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, let signed = Int64(exactly: number.doubleValue)
        else {
            throw GuestAPIError.invalidRequest("\(key) must be an integer")
        }
        return UInt64(bitPattern: signed)
    }

    // MARK: - Accessibility and OCR

    /// `observed` for `input.*` calls with `observe: true`. `executeInterface` takes `interfaceLock` itself.
    static func liveObservation(
        frontmost: () throws -> [String: Any] = { frontmostApp() },
        tree: () throws -> [String: Any] = { try executeInterface(.uiTree, ["visible_only": true, "max_elements": 500]) },
    ) throws -> [String: Any] {
        try GuestMethodArea.observation(frontmost: frontmost, tree: tree)
    }

    static func executeInterface(_ m: InterfaceMethod, _ params: [String: Any]) throws -> [String: Any] {
        interfaceLock.lock()
        defer { interfaceLock.unlock() }
        switch m {
        case .uiTree, .accessibilityTree:
            if let value = params["nested"] {
                guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                    throw GuestAPIError.invalidRequest("nested must be a boolean", hint: "true or false")
                }
            }
            if bool(params, "nested") {
                return try nestedHierarchy(params)
            }
            return try semanticElements(
                maxElements: (params["max_elements"] as? NSNumber)?.intValue ?? 500,
                visibleOnly: bool(params, "visible_only", default: true),
                clickableOnly: bool(params, "clickable_only"),
                limit: (params["limit"] as? NSNumber)?.intValue,
            )
        case .uiElementAt:
            return try elementAtForeground(x: requiredNumber(params, "x"), y: requiredNumber(params, "y"))
        case .uiTapElement:
            return try tapSemanticElement(selector(params), options: params)
        case .uiWait, .uiWaitGone:
            // Checked here so the refusal names timeout_ms in milliseconds;
            // IcliKit's own check speaks in seconds.
            let timeout = number(params, "timeout_ms", default: 10000)
            guard timeout.isFinite, (0 ... 60000).contains(timeout) else {
                throw GuestAPIError.invalidRequest("timeout_ms must be 0–60000")
            }
            return try waitForSemanticElement(selector(params), appear: m == .uiWait, timeout: timeout / 1000)
        case .uiOcr:
            try requireTextRecognition()
            return try recognizeScreen(
                languages: params["languages"] as? [String] ?? ["en-US"],
                minConfidence: Float(number(params, "min_confidence", default: 0.3)),
            )
        case .uiDescribe:
            try requireTextRecognition()
            return try describeScreen()
        case .uiElementActivate, .uiElementFocus, .uiElementSetValue, .uiElementAttributes:
            return try executeElement(m, params)
        }
    }

    /// IcliKit's OCR is Vision's, which watchOS does not ship: vphoned links
    /// it weakly, so its classes are nil on a watch.
    private static func requireTextRecognition() throws {
        guard NSClassFromString("VNRecognizeTextRequest") != nil else {
            throw GuestAPIError.unavailable("Text recognition needs Vision, which this guest does not have")
        }
    }

    private static func selector(_ params: [String: Any]) throws -> ElementSelector {
        try ElementSelector(
            text: optionalString(params, "text"),
            identifier: optionalString(params, "identifier"),
            role: optionalString(params, "role"),
            match: optionalString(params, "match") ?? "contains",
            index: (params["index"] as? NSNumber)?.intValue ?? 0,
        )
    }
}
