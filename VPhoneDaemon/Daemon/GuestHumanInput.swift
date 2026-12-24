import Foundation

// MARK: - Human Input Profiles

enum GuestSwipeProfile: String, Sendable, CaseIterable {
    case linear
    case human
    case flick
    case drag
}

enum GuestTapProfile: String, Sendable, CaseIterable {
    case linear
    case human
}

enum GuestHandedness: String, Sendable, CaseIterable {
    case right
    case left
}

struct GuestHumanProfileState: Equatable, Sendable {
    var enabled: Bool = false
    var swipeProfile: GuestSwipeProfile = .human
    var handedness: GuestHandedness = .right
    var sampleHz: Int = 60
    var imu: Bool = true
    var idleIMU: Bool = true
    var baseRoll: Double = 0.0
    var basePitch: Double = 52.0
    var baseYaw: Double = 0.0
    var jitter: Double = 1.0
    var pacing: Bool = false
    var minIntervalMs: Double = 180.0
    var maxIntervalMs: Double = 900.0
    var pauseProbability: Double = 0.08

    var dictionary: [String: Any] {
        [
            "base_pitch": basePitch,
            "base_roll": baseRoll,
            "base_yaw": baseYaw,
            "enabled": enabled,
            "handedness": handedness.rawValue,
            "idle_imu": idleIMU,
            "imu": imu,
            "jitter": jitter,
            "max_interval_ms": maxIntervalMs,
            "min_interval_ms": minIntervalMs,
            "pacing": pacing,
            "pause_probability": pauseProbability,
            "sample_hz": sampleHz,
            "swipe_profile": swipeProfile.rawValue,
        ]
    }
}

// MARK: - PRNG & Distributions

struct GuestSplitMix64: RandomNumberGenerator, Sendable {
    private var state: UInt64

    init(seed: UInt64? = nil) {
        if let seed {
            self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
        } else {
            var sys = SystemRandomNumberGenerator()
            let s = sys.next()
            self.state = s == 0 ? 0x9E37_79B9_7F4A_7C15 : s
        }
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform value in `[0, 1)`.
    mutating func nextUnit() -> Double {
        Double(next() >> 11) * (1.0 / Double(1 << 53))
    }

    mutating func nextUniform(_ low: Double, _ high: Double) -> Double {
        guard high > low else { return low }
        return low + (high - low) * nextUnit()
    }

    mutating func nextGaussian(mean: Double = 0.0, sigma: Double = 1.0) -> Double {
        let u1 = max(1e-12, nextUnit())
        let u2 = nextUnit()
        let z0 = sqrt(-2.0 * log(u1)) * cos(2.0 * .pi * u2)
        return mean + sigma * z0
    }

    /// Log-normal draw parameterized by median and log-space standard deviation.
    mutating func nextLogNormal(median: Double, sigma: Double, min lower: Double, max upper: Double) -> Double {
        guard median > 0 else { return lower }
        let value = median * exp(nextGaussian(mean: 0.0, sigma: sigma))
        return Swift.max(lower, Swift.min(upper, value))
    }
}

// MARK: - Profile Store & Macro-Rhythm Pacer

final class GuestHumanProfileStore: @unchecked Sendable {
    static let defaultStorageURL = URL(fileURLWithPath: "/private/var/db/vphoned/human-input.json")
    static let shared = GuestHumanProfileStore(storageURL: defaultStorageURL, persistImmediately: false)

    private static let knownKeys: Set<String> = [
        "enabled", "swipe_profile", "handedness", "sample_hz",
        "imu", "idle_imu", "base_roll", "base_pitch", "base_yaw",
        "jitter", "pacing", "min_interval_ms", "max_interval_ms", "pause_probability",
    ]

    private let lock = NSLock()
    private let storageURL: URL?
    private var persistenceArmed: Bool
    private var state = GuestHumanProfileState()
    private var lastActionUptime: Double?

    init(storageURL: URL? = nil, persistImmediately: Bool = true) {
        self.storageURL = storageURL
        self.persistenceArmed = storageURL != nil && persistImmediately
    }

    func snapshot() -> GuestHumanProfileState {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        state = GuestHumanProfileState()
        lastActionUptime = nil
    }

    /// Load persisted preferences if present, otherwise initialize with `defaultEnabled`.
    /// Intended for daemon startup on the guest before serving requests.
    @discardableResult
    func loadPersisted(defaultEnabled: Bool) -> GuestHumanProfileState {
        lock.lock()
        defer { lock.unlock() }
        persistenceArmed = storageURL != nil
        var base = GuestHumanProfileState()
        base.enabled = defaultEnabled
        if let storageURL,
           let data = try? Data(contentsOf: storageURL),
           let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let restored = try? Self.validatedState(applying: raw, to: base)
        {
            state = restored
            return restored
        }
        state = base
        return base
    }

    /// Update any subset of fields present in `params`, persisting when mutated,
    /// and return the updated state.
    func update(from params: [String: Any]) throws -> GuestHumanProfileState {
        let updated: GuestHumanProfileState
        let shouldPersist: Bool
        do {
            lock.lock()
            defer { lock.unlock() }
            let next = try Self.validatedState(applying: params, to: state)
            let mutated = params.keys.contains(where: Self.knownKeys.contains)
            if mutated {
                state = next
            }
            shouldPersist = mutated && persistenceArmed
            updated = state
        }
        if shouldPersist {
            persist(updated)
        }
        return updated
    }

    private func persist(_ snapshot: GuestHumanProfileState) {
        guard let storageURL else { return }
        do {
            let directory = storageURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(
                withJSONObject: snapshot.dictionary,
                options: [.prettyPrinted, .sortedKeys],
            )
            try data.write(to: storageURL, options: .atomic)
        } catch {
            NSLog("vphoned: could not persist human input profile to %@: %@",
                  storageURL.path, String(describing: error))
        }
    }

    private static func validatedState(
        applying params: [String: Any],
        to current: GuestHumanProfileState,
    ) throws -> GuestHumanProfileState {
        var next = current

        if let raw = params["enabled"] {
            next.enabled = try Self.parseBool(raw, key: "enabled")
        }
        if let raw = params["swipe_profile"] {
            guard let text = raw as? String, let parsed = GuestSwipeProfile(rawValue: text), parsed != .linear else {
                throw GuestAPIError.invalidRequest("swipe_profile must be human, flick or drag")
            }
            next.swipeProfile = parsed
        }
        if let raw = params["handedness"] {
            guard let text = raw as? String, let parsed = GuestHandedness(rawValue: text) else {
                throw GuestAPIError.invalidRequest("handedness must be right or left")
            }
            next.handedness = parsed
        }
        if let raw = params["sample_hz"] {
            let hz = try Self.parseInt(raw, key: "sample_hz")
            guard hz == 60 || hz == 120 else {
                throw GuestAPIError.invalidRequest("sample_hz must be 60 or 120")
            }
            next.sampleHz = hz
        }
        if let raw = params["imu"] {
            next.imu = try Self.parseBool(raw, key: "imu")
        }
        if let raw = params["idle_imu"] {
            next.idleIMU = try Self.parseBool(raw, key: "idle_imu")
        }
        if let raw = params["base_roll"] {
            let angle = try Self.parseNumber(raw, key: "base_roll")
            guard (-180.0 ... 180.0).contains(angle) else {
                throw GuestAPIError.invalidRequest("base_roll must be between -180 and 180")
            }
            next.baseRoll = angle
        }
        if let raw = params["base_pitch"] {
            let angle = try Self.parseNumber(raw, key: "base_pitch")
            guard (-90.0 ... 90.0).contains(angle) else {
                throw GuestAPIError.invalidRequest("base_pitch must be between -90 and 90")
            }
            next.basePitch = angle
        }
        if let raw = params["base_yaw"] {
            let angle = try Self.parseNumber(raw, key: "base_yaw")
            guard (-180.0 ... 180.0).contains(angle) else {
                throw GuestAPIError.invalidRequest("base_yaw must be between -180 and 180")
            }
            next.baseYaw = angle
        }
        if let raw = params["jitter"] {
            let jitter = try Self.parseNumber(raw, key: "jitter")
            guard (0.0 ... 2.0).contains(jitter) else {
                throw GuestAPIError.invalidRequest("jitter must be between 0 and 2")
            }
            next.jitter = jitter
        }
        if let raw = params["pacing"] {
            next.pacing = try Self.parseBool(raw, key: "pacing")
        }
        if let raw = params["min_interval_ms"] {
            let ms = try Self.parseNumber(raw, key: "min_interval_ms")
            guard (0.0 ... 30_000.0).contains(ms) else {
                throw GuestAPIError.invalidRequest("min_interval_ms must be between 0 and 30000")
            }
            next.minIntervalMs = ms
        }
        if let raw = params["max_interval_ms"] {
            let ms = try Self.parseNumber(raw, key: "max_interval_ms")
            guard (0.0 ... 60_000.0).contains(ms) else {
                throw GuestAPIError.invalidRequest("max_interval_ms must be between 0 and 60000")
            }
            next.maxIntervalMs = ms
        }
        if next.minIntervalMs > next.maxIntervalMs {
            throw GuestAPIError.invalidRequest("min_interval_ms must not exceed max_interval_ms")
        }
        if let raw = params["pause_probability"] {
            let prob = try Self.parseNumber(raw, key: "pause_probability")
            guard (0.0 ... 0.5).contains(prob) else {
                throw GuestAPIError.invalidRequest("pause_probability must be between 0 and 0.5")
            }
            next.pauseProbability = prob
        }

        return next
    }

    /// Compute the remaining inter-action delay (ms) to maintain realistic macro-rhythm.
    func computePacingDelayMs(nowUptime: Double, overrideEnabled: Bool? = nil, rng: inout GuestSplitMix64) -> Double {
        lock.lock()
        let current = state
        let previous = lastActionUptime
        lock.unlock()

        let active = overrideEnabled ?? (current.enabled && current.pacing)
        guard active, let previous, current.maxIntervalMs > 0 else { return 0.0 }

        let targetMs = GuestHumanInput.sampleActionIntervalMs(
            minMs: current.minIntervalMs,
            maxMs: current.maxIntervalMs,
            pauseProbability: current.pauseProbability,
            rng: &rng,
        )
        let elapsedMs = max(0.0, (nowUptime - previous) * 1000.0)
        return max(0.0, targetMs - elapsedMs)
    }

    func markActionCompleted(nowUptime: Double) {
        lock.lock()
        lastActionUptime = nowUptime
        lock.unlock()
    }

    private static func parseBool(_ value: Any, key: String) throws -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw GuestAPIError.invalidRequest("\(key) must be a boolean")
        }
        return number.boolValue
    }

    private static func parseNumber(_ value: Any, key: String) throws -> Double {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite
        else {
            throw GuestAPIError.invalidRequest("\(key) must be a finite number")
        }
        return number.doubleValue
    }

    private static func parseInt(_ value: Any, key: String) throws -> Int {
        let doubleValue = try parseNumber(value, key: key)
        guard let exact = Int(exactly: doubleValue) else {
            throw GuestAPIError.invalidRequest("\(key) must be an integer")
        }
        return exact
    }
}

struct GuestDigitizerGeometry: Equatable, Sendable {
    var width: Double
    var height: Double
    var referenceWidth: Double
    var referenceHeight: Double
    /// Upright interface orientation in degrees clockwise from portrait: 0, 90, 180 or 270.
    var orientation: Int

    var bounds: GuestHumanInput.Bounds {
        GuestHumanInput.Bounds(width: width, height: height)
    }

    var referenceBounds: GuestHumanInput.Bounds {
        GuestHumanInput.Bounds(width: referenceWidth, height: referenceHeight)
    }

    /// Map upright screen point coordinates into fixed-panel normalized 0..1 digitizer coordinates.
    func toNormalized(_ point: GuestHumanInput.Point) -> (x: Double, y: Double) {
        let rw = max(1.0, referenceWidth)
        let rh = max(1.0, referenceHeight)
        let nx: Double
        let ny: Double
        switch orientation {
        case 90:
            nx = point.y / rw
            ny = (rh - point.x) / rh
        case 180:
            nx = (rw - point.x) / rw
            ny = (rh - point.y) / rh
        case 270:
            nx = (rw - point.y) / rw
            ny = point.x / rh
        default:
            nx = point.x / rw
            ny = point.y / rh
        }
        return (max(0.0, min(1.0, nx)), max(0.0, min(1.0, ny)))
    }
}

// MARK: - Rich Touch & IMU Sample

struct GuestTouchSample: Equatable, Sendable {
    /// 0 = down, 1 = move, 3 = up, -1 = IMU-only recovery frame.
    var phase: Int32
    var x: Double
    var y: Double
    var offsetMs: Double
    var majorRadius: Double
    var minorRadius: Double
    var pressure: Double
    var quality: Double
    var density: Double
    var irregularity: Double
    var twist: Double
    var edge: Int32
    var hasIMU: Bool
    var rollDelta: Double
    var pitchDelta: Double
    var yawDelta: Double
    var gyroX: Double
    var gyroY: Double
    var gyroZ: Double
    var accelX: Double
    var accelY: Double
    var accelZ: Double
}

struct GuestTypingStep: Equatable, Sendable {
    var character: String
    var delayAfterMs: Double
    var hasIMU: Bool
    var rollDelta: Double
    var pitchDelta: Double
    var yawDelta: Double
    var gyroX: Double
    var gyroY: Double
    var gyroZ: Double
    var accelX: Double
    var accelY: Double
    var accelZ: Double
}

// MARK: - Human Kinematics & Motion Synthesis

enum GuestHumanInput {
    struct Point: Equatable, Sendable {
        var x: Double
        var y: Double
    }

    struct Bounds: Equatable, Sendable {
        var width: Double
        var height: Double

        func clamp(_ p: Point, margin: Double = 1.0) -> Point {
            let mx = min(margin, max(0.0, width * 0.05))
            let my = min(margin, max(0.0, height * 0.05))
            return Point(
                x: max(mx, min(width - mx, p.x)),
                y: max(my, min(height - my, p.y)),
            )
        }
    }

    /// Right-skewed inter-action interval (Log-Normal + occasional attention pause).
    static func sampleActionIntervalMs(
        minMs: Double,
        maxMs: Double,
        pauseProbability: Double,
        rng: inout GuestSplitMix64,
    ) -> Double {
        let lo = max(0.0, minMs)
        let hi = max(lo, maxMs)
        if hi <= 0 { return 0.0 }
        let median = max(1.0, lo + (hi - lo) * 0.38)
        let base = rng.nextLogNormal(median: median, sigma: 0.42, min: lo, max: hi)
        if pauseProbability > 0, rng.nextUnit() < pauseProbability {
            let pauseFactor = rng.nextUniform(1.3, 2.6)
            return min(15_000.0, max(base, hi * pauseFactor))
        }
        return base
    }

    /// Log-normal human tap hold duration (typical range ~45–135 ms, right-skewed).
    static func sampleTapHoldMs(rng: inout GuestSplitMix64) -> Double {
        rng.nextLogNormal(median: 74.0, sigma: 0.28, min: 45.0, max: 135.0)
    }

    // MARK: - Tap

    static func generateTap(
        at target: Point,
        bounds: Bounds,
        holdMs: Double? = nil,
        handedness: GuestHandedness = .right,
        sampleHz: Int = 60,
        jitterScale: Double = 1.0,
        coupleIMU: Bool = true,
        seed: UInt64? = nil,
    ) -> [GuestTouchSample] {
        var rng = GuestSplitMix64(seed: seed)
        let hz = sampleHz == 120 ? 120 : 60
        let jitter = max(0.0, min(2.0, jitterScale))
        let totalHoldMs: Double
        if let holdMs, holdMs.isFinite, holdMs > 0 {
            totalHoldMs = max(15.0, min(5000.0, holdMs))
        } else {
            totalHoldMs = sampleTapHoldMs(rng: &rng)
        }

        // Small landing dispersion (~2.2 pt sigma) so repeated taps don't hit identical coordinates.
        let landSigma = 2.2 * jitter
        let start = bounds.clamp(Point(
            x: target.x + rng.nextGaussian(sigma: landSigma),
            y: target.y + rng.nextGaussian(sigma: landSigma),
        ))

        // Subtle finger roll/drift direction while finger pad compresses and lifts.
        let driftAngle = rng.nextUniform(0.0, 2.0 * .pi)
        let driftMag = rng.nextUniform(0.35, 1.75) * jitter
        let liftMag = rng.nextUniform(0.25, 1.05) * jitter
        let liftAngle = driftAngle + rng.nextGaussian(sigma: 0.45)

        let timestamps = buildTimestamps(totalMs: totalHoldMs, sampleHz: hz, jitter: jitter, rng: &rng)
        let baseRadius = rng.nextUniform(4.6, 6.2)
        let ellipticity = rng.nextUniform(0.81, 0.93)
        let basePressure = rng.nextUniform(0.20, 0.36)
        let baseTwist = handedness == .right ? rng.nextUniform(-14.0, -3.0) : rng.nextUniform(3.0, 14.0)

        var samples: [GuestTouchSample] = []
        samples.reserveCapacity(timestamps.count + 8)

        for (index, tMs) in timestamps.enumerated() {
            let isDown = index == 0
            let isUp = index == timestamps.count - 1
            let tau = totalHoldMs > 0 ? min(1.0, max(0.0, tMs / totalHoldMs)) : 1.0

            // Smooth S-shaped micro-drift during contact plus distinct lift-off drift on `up`.
            let s = tau * tau * (3.0 - 2.0 * tau)
            var px = start.x + cos(driftAngle) * driftMag * s
            var py = start.y + sin(driftAngle) * driftMag * s
            if isUp {
                px += cos(liftAngle) * liftMag
                py += sin(liftAngle) * liftMag
            }
            let pt = bounds.clamp(Point(x: px, y: py), margin: 0.5)

            // Contact patch flattens rapidly after touchdown, peaks mid-tap, narrows at release.
            let contactEnvelope = sin(.pi * (0.14 + 0.78 * tau))
            let radius = isUp ? 0.0 : baseRadius * (0.72 + 0.30 * contactEnvelope)
            let minor = radius * ellipticity
            let pressure = isUp ? 0.0 : basePressure * (0.65 + 0.35 * contactEnvelope)
            let quality = isDown ? rng.nextUniform(0.72, 0.84) : (isUp ? rng.nextUniform(0.68, 0.78) : rng.nextUniform(0.88, 0.98))
            let density = isUp ? 0.0 : rng.nextUniform(0.76, 0.93)
            let irregularity = isUp ? 0.0 : rng.nextUniform(0.06, 0.18)

            samples.append(GuestTouchSample(
                phase: isDown ? 0 : (isUp ? 3 : 1),
                x: pt.x,
                y: pt.y,
                offsetMs: tMs,
                majorRadius: radius,
                minorRadius: minor,
                pressure: pressure,
                quality: quality,
                density: density,
                irregularity: irregularity,
                twist: baseTwist + 1.2 * (tau - 0.5),
                edge: 0,
                hasIMU: false,
                rollDelta: 0, pitchDelta: 0, yawDelta: 0,
                gyroX: 0, gyroY: 0, gyroZ: 0,
                accelX: 0, accelY: 0, accelZ: 0,
            ))
        }

        if coupleIMU {
            attachTapIMU(samples: &samples, tapPoint: start, bounds: bounds, handedness: handedness, rng: &rng)
        }
        return samples
    }

    // MARK: - Double Tap

    static func generateDoubleTap(
        at target: Point,
        bounds: Bounds,
        intervalSeconds: Double? = nil,
        handedness: GuestHandedness = .right,
        sampleHz: Int = 60,
        jitterScale: Double = 1.0,
        coupleIMU: Bool = true,
        seed: UInt64? = nil,
    ) -> [GuestTouchSample] {
        var rng = GuestSplitMix64(seed: seed)
        let hz = sampleHz == 120 ? 120 : 60
        let jitter = max(0.0, min(2.0, jitterScale))

        // First tap tends to be slightly crisper than an isolated single tap.
        let hold1 = rng.nextLogNormal(median: 58.0, sigma: 0.24, min: 36.0, max: 95.0)
        let hold2 = rng.nextLogNormal(median: 68.0, sigma: 0.25, min: 40.0, max: 115.0)

        let gapMs: Double
        if let intervalSeconds, intervalSeconds.isFinite, intervalSeconds > 0 {
            let variance = 1.0 + rng.nextGaussian(sigma: 0.12 * jitter)
            gapMs = max(35.0, min(1000.0, intervalSeconds * 1000.0 * max(0.75, min(1.25, variance))))
        } else {
            gapMs = rng.nextLogNormal(median: 105.0, sigma: 0.25, min: 62.0, max: 185.0)
        }

        let seed1 = rng.next()
        let seed2 = rng.next()
        let firstTap = generateTap(
            at: target,
            bounds: bounds,
            holdMs: hold1,
            handedness: handedness,
            sampleHz: hz,
            jitterScale: jitter,
            coupleIMU: false,
            seed: seed1,
        )

        // Second tap lands close to the first with natural finger re-landing scatter (<= 11 pt).
        let anchor = firstTap.first.map { Point(x: $0.x, y: $0.y) } ?? target
        let rawOffX = rng.nextGaussian(sigma: 2.6 * jitter)
        let rawOffY = rng.nextGaussian(sigma: 2.6 * jitter)
        let offMag = hypot(rawOffX, rawOffY)
        let maxOff = 11.0
        let scale = offMag > maxOff ? maxOff / offMag : 1.0
        let target2 = bounds.clamp(Point(x: anchor.x + rawOffX * scale, y: anchor.y + rawOffY * scale))

        let secondStartMs = (firstTap.last?.offsetMs ?? hold1) + gapMs
        var secondTap = generateTap(
            at: target2,
            bounds: bounds,
            holdMs: hold2,
            handedness: handedness,
            sampleHz: hz,
            jitterScale: jitter,
            coupleIMU: false,
            seed: seed2,
        )
        for i in secondTap.indices {
            secondTap[i].offsetMs += secondStartMs
        }

        var combined = firstTap + secondTap
        if coupleIMU {
            attachDoubleTapIMU(
                samples: &combined,
                firstEndIndex: firstTap.count - 1,
                secondStartMs: secondStartMs,
                tapPoint: anchor,
                bounds: bounds,
                handedness: handedness,
                rng: &rng,
            )
        }
        return combined
    }

    // MARK: - Long Press

    static func generateLongPress(
        at target: Point,
        bounds: Bounds,
        seconds: Double = 1.0,
        handedness: GuestHandedness = .right,
        sampleHz: Int = 60,
        jitterScale: Double = 1.0,
        coupleIMU: Bool = true,
        seed: UInt64? = nil,
    ) -> [GuestTouchSample] {
        var rng = GuestSplitMix64(seed: seed)
        let jitter = max(0.0, min(2.0, jitterScale))

        // Preserve gesture trigger threshold (>= 0.5s stays >= 0.52s) while varying naturally.
        let requestedMs = max(150.0, min(60_000.0, seconds * 1000.0))
        let variance = 1.0 + rng.nextGaussian(sigma: 0.04 * jitter)
        let floorMs = requestedMs >= 500.0 ? max(520.0, requestedMs * 0.94) : 150.0
        let totalMs = max(floorMs, min(60_000.0, requestedMs * max(0.90, min(1.12, variance))))

        // Keep long holds well within native sample cap while maintaining natural cadence.
        let targetHz = sampleHz == 120 ? 120 : 60
        let maxFrames = 2400.0
        let effectiveHz = max(20, min(targetHz, Int((maxFrames / max(0.2, totalMs / 1000.0)).rounded(.down))))

        let start = bounds.clamp(Point(
            x: target.x + rng.nextGaussian(sigma: 2.2 * jitter),
            y: target.y + rng.nextGaussian(sigma: 2.2 * jitter),
        ))

        let timestamps = buildTimestamps(totalMs: totalMs, sampleHz: effectiveHz, jitter: jitter, rng: &rng)
        let baseRadius = rng.nextUniform(5.0, 6.6)
        let ellipticity = rng.nextUniform(0.81, 0.93)
        let basePressure = rng.nextUniform(0.26, 0.44)
        let baseTwist = handedness == .right ? rng.nextUniform(-14.0, -3.0) : rng.nextUniform(3.0, 14.0)

        // Smooth bounded micro-tremor strictly inside UILongPressGestureRecognizer.allowableMovement (10 pt).
        let tremorAmp = min(2.0, rng.nextUniform(0.45, 1.55) * jitter)
        let f1 = rng.nextUniform(1.1, 2.3)
        let f2 = rng.nextUniform(2.7, 4.3)
        let p1 = rng.nextUniform(0.0, 2.0 * .pi)
        let p2 = rng.nextUniform(0.0, 2.0 * .pi)
        let breathPhase = rng.nextUniform(0.0, 2.0 * .pi)
        let liftAngle = rng.nextUniform(0.0, 2.0 * .pi)
        let liftMag = rng.nextUniform(0.35, 1.35) * max(0.3, jitter)

        var samples: [GuestTouchSample] = []
        samples.reserveCapacity(timestamps.count + 8)

        for (i, tMs) in timestamps.enumerated() {
            let isDown = i == 0
            let isUp = i == timestamps.count - 1
            let isPenultimate = timestamps.count >= 3 && i == timestamps.count - 2
            let tSec = tMs / 1000.0
            let ramp = min(1.0, tMs / 45.0)

            var px = start.x
            var py = start.y
            if !isDown {
                let settle = min(1.0, tMs / 120.0)
                px += settle * tremorAmp * (0.65 * sin(2.0 * .pi * f1 * tSec + p1) + 0.35 * cos(2.0 * .pi * f2 * tSec + p2))
                py += settle * tremorAmp * (0.65 * cos(2.0 * .pi * (f1 * 0.87) * tSec + p2) + 0.35 * sin(2.0 * .pi * (f2 * 1.13) * tSec + p1))
            }
            if isUp {
                px += cos(liftAngle) * liftMag
                py += sin(liftAngle) * liftMag
            }
            let pt = bounds.clamp(Point(x: px, y: py), margin: 0.5)

            let breath = 0.28 * sin(2.0 * .pi * 0.45 * tSec + breathPhase)
            let radius: Double
            if isUp {
                radius = 0.0
            } else if isDown {
                radius = baseRadius * 0.74
            } else if isPenultimate {
                radius = baseRadius * rng.nextUniform(0.60, 0.76)
            } else {
                radius = max(3.2, baseRadius * (0.76 + 0.26 * ramp) + breath)
            }
            let minor = radius * ellipticity
            let pressure = isUp ? 0.0 : max(0.08, min(0.90, basePressure * (radius / baseRadius)))
            let quality = isDown ? rng.nextUniform(0.74, 0.85) : (isUp ? rng.nextUniform(0.68, 0.78) : rng.nextUniform(0.90, 0.98))

            samples.append(GuestTouchSample(
                phase: isDown ? 0 : (isUp ? 3 : 1),
                x: pt.x, y: pt.y, offsetMs: tMs,
                majorRadius: radius, minorRadius: minor,
                pressure: pressure, quality: quality,
                density: isUp ? 0.0 : rng.nextUniform(0.78, 0.94),
                irregularity: isUp ? 0.0 : rng.nextUniform(0.06, 0.17),
                twist: baseTwist + 0.9 * sin(2.0 * .pi * 0.5 * tSec + p1),
                edge: 0,
                hasIMU: false,
                rollDelta: 0, pitchDelta: 0, yawDelta: 0,
                gyroX: 0, gyroY: 0, gyroZ: 0,
                accelX: 0, accelY: 0, accelZ: 0,
            ))
        }

        if coupleIMU {
            attachLongPressIMU(samples: &samples, pressPoint: start, bounds: bounds, handedness: handedness, rng: &rng)
        }
        return samples
    }

    // MARK: - Human Typing Rhythm

    /// Synthesize per-character typing intervals with log-normal cadence, word/punctuation
    /// micro-pauses, shift/symbol transition overhead, and optional thumb-typing IMU pulses.
    static func generateTypingPlan(
        for text: String,
        baseDelayMs: Double? = nil,
        jitterScale: Double = 1.0,
        coupleIMU: Bool = true,
        seed: UInt64? = nil,
    ) -> [GuestTypingStep] {
        let chars = Array(text)
        guard !chars.isEmpty else { return [] }

        var rng = GuestSplitMix64(seed: seed)
        let jitter = max(0.0, min(2.0, jitterScale))
        let baseMedian: Double
        if let baseDelayMs, baseDelayMs.isFinite {
            baseMedian = max(0.0, min(1000.0, baseDelayMs))
        } else {
            baseMedian = rng.nextUniform(82.0, 118.0)
        }

        enum CharClass { case lower, upper, digit, space, punctuation, other }
        func classify(_ c: Character) -> CharClass {
            if c.isWhitespace || c.isNewline { return .space }
            if c.isNumber { return .digit }
            if c.isLetter { return c.isUppercase ? .upper : .lower }
            if c.isPunctuation || c.isSymbol { return .punctuation }
            return .other
        }
        // Rough horizontal thumb column (-1 left .. +1 right) on QWERTY for subtle roll torque.
        let leftKeys = Set("qwertasdfgzxcvb12345")
        let rightKeys = Set("yuiophjklnm67890-=[];',./")

        var steps: [GuestTypingStep] = []
        steps.reserveCapacity(chars.count)

        for i in 0 ..< chars.count {
            let current = chars[i]
            let isLast = i == chars.count - 1
            var delayMs = 0.0

            if !isLast && baseMedian > 0 {
                let next = chars[i + 1]
                let curClass = classify(current)
                let nextClass = classify(next)

                var multiplier = 1.0
                if current == next {
                    multiplier *= 0.78 // rapid same-key double press
                } else if curClass == .space || curClass == .punctuation {
                    multiplier *= rng.nextUniform(1.25, 1.75) // word/clause boundary pause
                } else if curClass != nextClass &&
                    ((curClass == .lower && nextClass == .upper) ||
                     (curClass == .lower && (nextClass == .digit || nextClass == .punctuation)) ||
                     ((curClass == .digit || curClass == .punctuation) && nextClass == .lower)) {
                    multiplier *= rng.nextUniform(1.25, 1.55) // Shift / 123 keyboard layer switch
                }

                let sigma = 0.34 * max(0.20, jitter)
                let targetMedian = baseMedian * multiplier
                let lo = max(12.0, targetMedian * 0.42)
                let hi = min(1500.0, max(lo + 10.0, targetMedian * 2.6))
                delayMs = rng.nextLogNormal(median: targetMedian, sigma: sigma, min: lo, max: hi)

                // Occasional brief hesitation on longer input strings (~4% chance).
                if chars.count >= 6 && rng.nextUnit() < 0.04 * min(1.5, jitter) {
                    delayMs = min(1500.0, delayMs + rng.nextUniform(150.0, 380.0))
                }
            }

            let lowerChar = current.lowercased().first ?? " "
            let side: Double = leftKeys.contains(lowerChar) ? -1.0 : (rightKeys.contains(lowerChar) ? 1.0 : 0.0)
            let impulse = coupleIMU ? rng.nextUniform(0.75, 1.25) : 0.0
            let roll = side * 0.18 * impulse + (coupleIMU ? rng.nextGaussian(sigma: 0.04) : 0.0)
            let pitch = (-0.20 * impulse) + (coupleIMU ? rng.nextGaussian(sigma: 0.04) : 0.0)
            let yaw = coupleIMU ? rng.nextGaussian(sigma: 0.03) : 0.0

            steps.append(GuestTypingStep(
                character: String(current),
                delayAfterMs: delayMs,
                hasIMU: coupleIMU,
                rollDelta: roll,
                pitchDelta: pitch,
                yawDelta: yaw,
                gyroX: coupleIMU ? pitch * (Double.pi / 180.0) / 0.03 + rng.nextGaussian(sigma: 0.008) : 0.0,
                gyroY: coupleIMU ? roll * (Double.pi / 180.0) / 0.03 + rng.nextGaussian(sigma: 0.008) : 0.0,
                gyroZ: coupleIMU ? rng.nextGaussian(sigma: 0.004) : 0.0,
                accelX: coupleIMU ? side * 0.006 * impulse : 0.0,
                accelY: coupleIMU ? rng.nextGaussian(sigma: 0.003) : 0.0,
                accelZ: coupleIMU ? -rng.nextUniform(0.015, 0.038) * impulse : 0.0,
            ))
        }
        return steps
    }

    // MARK: - Swipe

    static func generateSwipe(
        from rawStart: Point,
        to rawEnd: Point,
        bounds: Bounds,
        profile requestedProfile: GuestSwipeProfile = .human,
        durationSeconds: Double? = nil,
        handedness: GuestHandedness = .right,
        sampleHz: Int = 60,
        jitterScale: Double = 1.0,
        edge: Int32 = 0,
        coupleIMU: Bool = true,
        seed: UInt64? = nil,
    ) -> [GuestTouchSample] {
        var rng = GuestSplitMix64(seed: seed)
        let hz = sampleHz == 120 ? 120 : 60
        let jitter = max(0.0, min(2.0, jitterScale))

        let chordDx = rawEnd.x - rawStart.x
        let chordDy = rawEnd.y - rawStart.y
        let rawDistance = hypot(chordDx, chordDy)

        // Auto-select flick vs drag for `.human` based on requested duration and travel distance.
        let effectiveProfile: GuestSwipeProfile
        switch requestedProfile {
        case .flick, .drag:
            effectiveProfile = requestedProfile
        case .human, .linear:
            if let durationSeconds, durationSeconds >= 0.55 {
                effectiveProfile = .drag
            } else if rawDistance < 45.0 {
                effectiveProfile = .drag
            } else {
                effectiveProfile = .flick
            }
        }

        // Compute realistic duration using Fitts's Law when caller omitted seconds,
        // or add tiny organic variance around caller-supplied seconds.
        let totalMs: Double
        if let durationSeconds, durationSeconds.isFinite, durationSeconds > 0 {
            let variance = 1.0 + rng.nextGaussian(sigma: 0.035 * jitter)
            totalMs = max(60.0, min(60_000.0, durationSeconds * 1000.0 * max(0.85, min(1.15, variance))))
        } else if effectiveProfile == .flick {
            let fitts = 115.0 + 58.0 * log2(max(rawDistance, 10.0) / 36.0 + 1.0)
            totalMs = max(140.0, min(460.0, fitts * exp(rng.nextGaussian(sigma: 0.14))))
        } else {
            let fitts = 240.0 + 135.0 * log2(max(rawDistance, 10.0) / 28.0 + 1.0)
            totalMs = max(300.0, min(1400.0, fitts * exp(rng.nextGaussian(sigma: 0.12))))
        }

        // Landing dispersion at endpoints (keep edge axis anchored when `edge != 0`).
        let endpointSigma = min(12.0, max(1.5, rawDistance * 0.035)) * jitter
        var startDx = rng.nextGaussian(sigma: endpointSigma)
        var startDy = rng.nextGaussian(sigma: endpointSigma)
        if edge & (4 | 8) != 0 { startDx = 0.0 }
        if edge & (1 | 2) != 0 { startDy = 0.0 }
        let start = bounds.clamp(Point(x: rawStart.x + startDx, y: rawStart.y + startDy), margin: edge != 0 ? 0.0 : 1.0)
        let end = bounds.clamp(Point(
            x: rawEnd.x + rng.nextGaussian(sigma: endpointSigma),
            y: rawEnd.y + rng.nextGaussian(sigma: endpointSigma),
        ), margin: 1.0)

        let dx = end.x - start.x
        let dy = end.y - start.y
        let distance = max(1e-3, hypot(dx, dy))
        let ux = dx / distance
        let uy = dy / distance
        let nx = -uy
        let ny = ux

        // Asymmetric thumb-arc Bézier control points.
        let handSign: Double = handedness == .right ? 1.0 : -1.0
        let naturalSign: Double = (abs(dy) >= abs(dx) ? (dy < 0 ? handSign : -handSign) : handSign)
        let bowSign: Double = rng.nextUnit() < 0.85 ? naturalSign : -naturalSign
        let bowFraction = rng.nextUniform(0.03, 0.105) * max(0.25, jitter)
        let c1Offset = bowSign * distance * bowFraction * rng.nextUniform(0.82, 1.18)
        let c2Offset = bowSign * distance * bowFraction * rng.nextUniform(0.68, 1.25)

        let p1 = Point(x: start.x + dx * 0.32 + nx * c1Offset, y: start.y + dy * 0.32 + ny * c1Offset)
        let p2 = Point(x: start.x + dx * 0.68 + nx * c2Offset, y: start.y + dy * 0.68 + ny * c2Offset)

        // Smooth low-frequency physiological tremor parameters (C-infinity, never white noise).
        let freq1 = rng.nextUniform(2.6, 4.4)
        let freq2 = rng.nextUniform(5.0, 7.6)
        let phase1 = rng.nextUniform(0.0, 2.0 * .pi)
        let phase2 = rng.nextUniform(0.0, 2.0 * .pi)
        let tremorNormalAmp = rng.nextUniform(0.35, 1.25) * jitter
        let tremorTangentAmp = rng.nextUniform(0.15, 0.55) * jitter

        // Build hardware-cadence timestamps plus pre-move engagement and optional drag dwell.
        let timestamps = buildTimestamps(totalMs: totalMs, sampleHz: hz, jitter: jitter, rng: &rng)
        let progress = buildProgressProfile(
            timestamps: timestamps,
            totalMs: totalMs,
            profile: effectiveProfile,
            distance: distance,
            rng: &rng,
        )

        // Optional gentle overshoot & settle on longer drags.
        let overshootAmp: Double = (effectiveProfile == .drag && distance >= 90.0 && rng.nextUnit() < 0.45)
            ? rng.nextUniform(3.0, min(12.0, distance * 0.06)) * jitter
            : 0.0

        // Finger contact patch physics.
        let baseRadius = rng.nextUniform(4.7, 6.3)
        let ellipticity = rng.nextUniform(0.80, 0.93)
        let basePressure = rng.nextUniform(0.18, 0.36)
        let baseTwist = handedness == .right ? rng.nextUniform(-15.0, -4.0) : rng.nextUniform(4.0, 15.0)
        let twistDelta = rng.nextGaussian(sigma: 2.8)
        let ripplePhase = rng.nextUniform(0.0, 2.0 * .pi)

        // Compute normalized instantaneous speeds so contact pressure/radius respond realistically.
        var speeds = Array(repeating: 0.0, count: timestamps.count)
        var maxSpeed = 1e-6
        for i in 1 ..< timestamps.count {
            let dt = max(1.0, timestamps[i] - timestamps[i - 1])
            let v = abs(progress[i] - progress[i - 1]) / dt
            speeds[i] = v
            if v > maxSpeed { maxSpeed = v }
        }

        var samples: [GuestTouchSample] = []
        samples.reserveCapacity(timestamps.count + 10)

        for i in 0 ..< timestamps.count {
            let tMs = timestamps[i]
            let tSec = tMs / 1000.0
            let tau = totalMs > 0 ? min(1.0, max(0.0, tMs / totalMs)) : 1.0
            let s = progress[i]
            let isDown = i == 0
            let isUp = i == timestamps.count - 1
            let isPenultimate = timestamps.count >= 3 && i == timestamps.count - 2

            let basePt = cubicBezier(p0: start, p1: p1, p2: p2, p3: end, t: s)
            let window = sin(.pi * tau)
            let tremorN = window * tremorNormalAmp * (0.65 * sin(2.0 * .pi * freq1 * tSec + phase1) +
                                                      0.35 * sin(2.0 * .pi * freq2 * tSec + phase2))
            let tremorT = window * tremorTangentAmp * sin(2.0 * .pi * (freq1 * 1.15) * tSec + phase2)

            // Smooth overshoot bump peaking near tau = 0.84 and settling to 0 by tau = 1.0.
            let overshoot: Double
            if overshootAmp > 0, tau > 0.65 {
                let u = (tau - 0.65) / 0.35
                overshoot = overshootAmp * sin(.pi * u) * sin(.pi * u) * (1.0 - u) * 2.1
            } else {
                overshoot = 0.0
            }

            var px = basePt.x + nx * tremorN + ux * (tremorT + overshoot)
            var py = basePt.y + ny * tremorN + uy * (tremorT + overshoot)

            // Lift-off drift on `up` so the final frame never duplicates the last move identically.
            if isUp {
                let liftAlong = (effectiveProfile == .flick ? rng.nextUniform(1.0, 2.8) : rng.nextUniform(0.4, 1.3)) * max(0.3, jitter)
                let liftSide = rng.nextGaussian(sigma: 0.65) * max(0.3, jitter)
                px += ux * liftAlong + nx * liftSide
                py += uy * liftAlong + ny * liftSide
            }
            let clamped = bounds.clamp(Point(x: px, y: py), margin: (isDown && edge != 0) ? 0.0 : 0.5)

            // Contact area & pressure curve: touchdown ramp -> speed-coupled glide -> rapid lift-off shrink.
            let vNorm = speeds[i] / maxSpeed
            let ramp = min(1.0, tMs / 35.0)
            let breathing = 0.20 * sin(2.0 * .pi * 2.2 * tSec + ripplePhase)
            let radius: Double
            if isUp {
                radius = 0.0
            } else if isDown {
                radius = baseRadius * 0.74
            } else if isPenultimate {
                radius = baseRadius * rng.nextUniform(0.56, 0.72)
            } else {
                let contactFactor = (0.76 + 0.24 * ramp) * (1.0 - 0.10 * vNorm)
                radius = max(2.8, baseRadius * contactFactor + breathing)
            }
            let minor = radius * ellipticity
            let pressure = isUp ? 0.0 : max(0.05, min(0.85, basePressure * (radius / baseRadius)))
            let quality = isDown ? rng.nextUniform(0.72, 0.84) :
                (isUp ? rng.nextUniform(0.66, 0.78) : rng.nextUniform(0.86, 0.98))
            let density = isUp ? 0.0 : rng.nextUniform(0.74, 0.94)
            let irregularity = isUp ? 0.0 : rng.nextUniform(0.06, 0.20)

            samples.append(GuestTouchSample(
                phase: isDown ? 0 : (isUp ? 3 : 1),
                x: clamped.x,
                y: clamped.y,
                offsetMs: tMs,
                majorRadius: radius,
                minorRadius: minor,
                pressure: pressure,
                quality: quality,
                density: density,
                irregularity: irregularity,
                twist: baseTwist + twistDelta * s,
                edge: edge,
                hasIMU: false,
                rollDelta: 0, pitchDelta: 0, yawDelta: 0,
                gyroX: 0, gyroY: 0, gyroZ: 0,
                accelX: 0, accelY: 0, accelZ: 0,
            ))
        }

        if coupleIMU {
            attachSwipeIMU(samples: &samples, bounds: bounds, handedness: handedness, rng: &rng)
        }
        return samples
    }

    // MARK: - Multi-Point Drag

    static func generateDrag(
        points rawPoints: [Point],
        bounds: Bounds,
        seconds: Double = 0.5,
        holdSeconds: Double = 0.5,
        handedness: GuestHandedness = .right,
        sampleHz: Int = 60,
        jitterScale: Double = 1.0,
        coupleIMU: Bool = true,
        seed: UInt64? = nil,
    ) -> [GuestTouchSample] {
        guard rawPoints.count >= 2 else { return [] }
        var rng = GuestSplitMix64(seed: seed)
        let hz = sampleHz == 120 ? 120 : 60
        let jitter = max(0.0, min(2.0, jitterScale))

        // Disperse waypoints subtly while preserving path shape.
        let waypoints = rawPoints.map { pt -> Point in
            bounds.clamp(Point(
                x: pt.x + rng.nextGaussian(sigma: 2.5 * jitter),
                y: pt.y + rng.nextGaussian(sigma: 2.5 * jitter),
            ))
        }

        let holdMs = max(0.0, min(60_000.0, holdSeconds * 1000.0))
        let moveMs = max(60.0, min(60_000.0, seconds * 1000.0))

        // Cumulative arc length across segments.
        var cumLen: [Double] = [0.0]
        for i in 1 ..< waypoints.count {
            let d = hypot(waypoints[i].x - waypoints[i - 1].x, waypoints[i].y - waypoints[i - 1].y)
            cumLen.append(cumLen[i - 1] + max(1e-3, d))
        }
        let totalLen = max(1e-3, cumLen.last ?? 1.0)

        let baseRadius = rng.nextUniform(4.8, 6.4)
        let ellipticity = rng.nextUniform(0.80, 0.92)
        let basePressure = rng.nextUniform(0.22, 0.40)
        let baseTwist = handedness == .right ? rng.nextUniform(-14.0, -4.0) : rng.nextUniform(4.0, 14.0)
        let phase1 = rng.nextUniform(0.0, 2.0 * .pi)
        let phase2 = rng.nextUniform(0.0, 2.0 * .pi)

        var samples: [GuestTouchSample] = []

        // Hold phase at first point with subtle contact settlement tremor.
        let holdInterval = 1000.0 / Double(min(hz, 60))
        var tMs = 0.0
        var firstFrame = true
        while tMs < holdMs || firstFrame {
            let tSec = tMs / 1000.0
            let driftX = firstFrame ? 0.0 : 0.45 * jitter * sin(2.0 * .pi * 3.1 * tSec + phase1)
            let driftY = firstFrame ? 0.0 : 0.45 * jitter * cos(2.0 * .pi * 2.7 * tSec + phase2)
            let pt = bounds.clamp(Point(x: waypoints[0].x + driftX, y: waypoints[0].y + driftY), margin: 0.5)
            let ramp = min(1.0, tMs / 40.0)
            let radius = baseRadius * (0.75 + 0.25 * ramp)
            samples.append(GuestTouchSample(
                phase: firstFrame ? 0 : 1,
                x: pt.x, y: pt.y, offsetMs: tMs,
                majorRadius: radius, minorRadius: radius * ellipticity,
                pressure: basePressure * (0.75 + 0.25 * ramp),
                quality: firstFrame ? 0.78 : 0.93,
                density: 0.85, irregularity: 0.11, twist: baseTwist, edge: 0,
                hasIMU: false, rollDelta: 0, pitchDelta: 0, yawDelta: 0,
                gyroX: 0, gyroY: 0, gyroZ: 0, accelX: 0, accelY: 0, accelZ: 0,
            ))
            firstFrame = false
            if holdMs <= 0 { break }
            tMs += max(8.0, holdInterval + rng.nextGaussian(sigma: 0.5 * jitter))
        }

        // Move phase using Minimum-Jerk global progress along smoothed polyline.
        let moveTimestamps = buildTimestamps(totalMs: moveMs, sampleHz: hz, jitter: jitter, rng: &rng)
        let baseOffset = holdMs
        for (idx, relMs) in moveTimestamps.enumerated() where idx > 0 {
            let tau = min(1.0, max(0.0, relMs / moveMs))
            let s = tau * tau * tau * (10.0 + tau * (-15.0 + 6.0 * tau)) // Minimum-Jerk
            let targetDist = s * totalLen
            let isUp = idx == moveTimestamps.count - 1
            let isPenultimate = moveTimestamps.count >= 3 && idx == moveTimestamps.count - 2

            let rawPt = samplePolylineSmooth(waypoints: waypoints, cumLen: cumLen, distance: targetDist)
            let tSec = (baseOffset + relMs) / 1000.0
            let window = sin(.pi * tau)
            var px = rawPt.x + window * 0.75 * jitter * sin(2.0 * .pi * 3.4 * tSec + phase1)
            var py = rawPt.y + window * 0.75 * jitter * cos(2.0 * .pi * 4.7 * tSec + phase2)
            if isUp {
                px += rng.nextGaussian(sigma: 0.75 * max(0.3, jitter))
                py += rng.nextGaussian(sigma: 0.75 * max(0.3, jitter))
            }
            let pt = bounds.clamp(Point(x: px, y: py), margin: 0.5)
            let radius = isUp ? 0.0 : (isPenultimate ? baseRadius * 0.65 : baseRadius * rng.nextUniform(0.94, 1.04))

            samples.append(GuestTouchSample(
                phase: isUp ? 3 : 1,
                x: pt.x, y: pt.y, offsetMs: baseOffset + relMs,
                majorRadius: radius, minorRadius: radius * ellipticity,
                pressure: isUp ? 0.0 : basePressure * (radius / baseRadius),
                quality: isUp ? 0.72 : 0.92,
                density: isUp ? 0.0 : 0.85,
                irregularity: isUp ? 0.0 : 0.12,
                twist: baseTwist + 2.0 * (s - 0.5), edge: 0,
                hasIMU: false, rollDelta: 0, pitchDelta: 0, yawDelta: 0,
                gyroX: 0, gyroY: 0, gyroZ: 0, accelX: 0, accelY: 0, accelZ: 0,
            ))
        }

        if coupleIMU {
            attachSwipeIMU(samples: &samples, bounds: bounds, handedness: handedness, rng: &rng)
        }
        return samples
    }

    // MARK: - Internal Trajectory Helpers

    private static func cubicBezier(p0: Point, p1: Point, p2: Point, p3: Point, t: Double) -> Point {
        let u = 1.0 - t
        let uu = u * u
        let tt = t * t
        let w0 = uu * u
        let w1 = 3.0 * uu * t
        let w2 = 3.0 * u * tt
        let w3 = tt * t
        return Point(
            x: w0 * p0.x + w1 * p1.x + w2 * p2.x + w3 * p3.x,
            y: w0 * p0.y + w1 * p1.y + w2 * p2.y + w3 * p3.y,
        )
    }

    private static func samplePolylineSmooth(waypoints: [Point], cumLen: [Double], distance: Double) -> Point {
        guard waypoints.count >= 2 else { return waypoints.first ?? Point(x: 0, y: 0) }
        var seg = 0
        while seg + 1 < cumLen.count - 1 && cumLen[seg + 1] < distance {
            seg += 1
        }
        let segStart = cumLen[seg]
        let segLen = max(1e-3, cumLen[seg + 1] - segStart)
        let t = max(0.0, min(1.0, (distance - segStart) / segLen))

        // Catmull-Rom blend for smooth C1 corners through interior waypoints.
        let p0 = waypoints[max(0, seg - 1)]
        let p1 = waypoints[seg]
        let p2 = waypoints[seg + 1]
        let p3 = waypoints[min(waypoints.count - 1, seg + 2)]
        let t2 = t * t
        let t3 = t2 * t
        let x = 0.5 * ((2.0 * p1.x) +
                       (-p0.x + p2.x) * t +
                       (2.0 * p0.x - 5.0 * p1.x + 4.0 * p2.x - p3.x) * t2 +
                       (-p0.x + 3.0 * p1.x - 3.0 * p2.x + p3.x) * t3)
        let y = 0.5 * ((2.0 * p1.y) +
                       (-p0.y + p2.y) * t +
                       (2.0 * p0.y - 5.0 * p1.y + 4.0 * p2.y - p3.y) * t2 +
                       (-p0.y + 3.0 * p1.y - 3.0 * p2.y + p3.y) * t3)
        return Point(x: x, y: y)
    }

    private static func buildTimestamps(
        totalMs: Double,
        sampleHz: Int,
        jitter: Double,
        rng: inout GuestSplitMix64,
    ) -> [Double] {
        let baseDt = 1000.0 / Double(sampleHz)
        let clockSigma = min(0.65, baseDt * 0.04) * max(0.25, jitter)
        var times: [Double] = [0.0]
        var cursor = 0.0
        while true {
            let dt = max(2.0, baseDt + rng.nextGaussian(sigma: clockSigma))
            let next = cursor + dt
            if next >= totalMs - baseDt * 0.35 {
                break
            }
            times.append(next)
            cursor = next
        }
        let finalT = max(times.last! + 2.0, totalMs)
        times.append(finalT)
        return times
    }

    private static func buildProgressProfile(
        timestamps: [Double],
        totalMs: Double,
        profile: GuestSwipeProfile,
        distance: Double,
        rng: inout GuestSplitMix64,
    ) -> [Double] {
        let n = timestamps.count
        guard n >= 2 else { return [0.0] }

        if profile == .flick {
            // Asymmetric bell velocity curve peaking early-mid with strong lift-off speed
            // so iOS UIScrollView triggers realistic inertial scrolling.
            let peakTau = max(0.26, min(0.50, rng.nextGaussian(mean: 0.37, sigma: 0.05)))
            let endVelocityRatio = rng.nextUniform(0.42, 0.74)
            let engageMs = min(totalMs * 0.12, rng.nextUniform(8.0, 20.0))

            var cumulative = Array(repeating: 0.0, count: n)
            for i in 1 ..< n {
                let tMid = 0.5 * (timestamps[i - 1] + timestamps[i])
                let dt = max(0.5, timestamps[i] - timestamps[i - 1])
                let v: Double
                if tMid < engageMs {
                    v = 0.06 + 0.10 * (tMid / max(1.0, engageMs))
                } else {
                    let tau = min(1.0, max(0.0, (tMid - engageMs) / max(1.0, totalMs - engageMs)))
                    if tau <= peakTau {
                        let q = sin(0.5 * .pi * (tau / peakTau))
                        v = 0.14 + 0.86 * q * q
                    } else {
                        let q = cos(0.5 * .pi * ((tau - peakTau) / max(1e-4, 1.0 - peakTau)))
                        v = endVelocityRatio + (1.0 - endVelocityRatio) * q * q
                    }
                }
                cumulative[i] = cumulative[i - 1] + v * dt
            }
            let total = max(1e-9, cumulative[n - 1])
            return cumulative.map { $0 / total }
        }

        // Drag: skewed Minimum-Jerk with pre-move engagement and subtle pre-release dwell.
        let gamma = rng.nextUniform(0.88, 1.12)
        let engageMs = min(totalMs * 0.10, rng.nextUniform(10.0, 24.0))
        let dwellMs = distance >= 40.0 ? min(totalMs * 0.12, rng.nextUniform(14.0, 48.0)) : 0.0
        let activeSpan = max(1.0, totalMs - engageMs - dwellMs)

        var progress = Array(repeating: 0.0, count: n)
        for i in 1 ..< n {
            let t = timestamps[i]
            if t <= engageMs {
                progress[i] = 0.004 * (t / max(1.0, engageMs))
            } else if t >= totalMs - dwellMs {
                let u = dwellMs > 0 ? (t - (totalMs - dwellMs)) / dwellMs : 1.0
                progress[i] = 0.996 + 0.004 * min(1.0, max(0.0, u))
            } else {
                let raw = (t - engageMs) / activeSpan
                let tau = pow(min(1.0, max(0.0, raw)), gamma)
                let mj = tau * tau * tau * (10.0 + tau * (-15.0 + 6.0 * tau))
                progress[i] = 0.004 + 0.992 * mj
            }
        }
        progress[0] = 0.0
        progress[n - 1] = 1.0
        return progress
    }

    // MARK: - Coupled IMU Micro-Motion Synthesis

    private static func attachTapIMU(
        samples: inout [GuestTouchSample],
        tapPoint: Point,
        bounds: Bounds,
        handedness: GuestHandedness,
        rng: inout GuestSplitMix64,
    ) {
        guard let last = samples.last else { return }
        let holdMs = max(20.0, last.offsetMs)

        // Lever arms from phone center (-1..+1): tapping near top/side produces realistic tilt torque.
        let normX = (tapPoint.x / max(1.0, bounds.width)) * 2.0 - 1.0
        let normY = (tapPoint.y / max(1.0, bounds.height)) * 2.0 - 1.0
        let impulseStrength = rng.nextUniform(0.75, 1.35)
        let peakPitch = (-0.28 - 0.32 * (-normY)) * impulseStrength // degrees
        let peakRoll = (normX * 0.35 + (handedness == .right ? -0.10 : 0.10)) * impulseStrength
        let peakYaw = rng.nextGaussian(sigma: 0.08)
        let zImpulseG = -rng.nextUniform(0.025, 0.062) * impulseStrength

        // Append ~85 ms damped recovery tail after lift-off so IMU returns smoothly to baseline.
        let tailFrames = 5
        let tailDt = 16.67
        for step in 1 ... tailFrames {
            samples.append(GuestTouchSample(
                phase: -1, x: last.x, y: last.y, offsetMs: last.offsetMs + Double(step) * tailDt,
                majorRadius: 0, minorRadius: 0, pressure: 0, quality: 0, density: 0, irregularity: 0, twist: 0,
                edge: 0, hasIMU: true,
                rollDelta: 0, pitchDelta: 0, yawDelta: 0,
                gyroX: 0, gyroY: 0, gyroZ: 0, accelX: 0, accelY: 0, accelZ: 0,
            ))
        }

        let omega = 2.0 * .pi * rng.nextUniform(4.5, 6.8)
        let decayTau = rng.nextUniform(0.032, 0.052)

        var prevRoll = 0.0
        var prevPitch = 0.0
        var prevYaw = 0.0
        var prevT = 0.0

        for i in 0 ..< samples.count {
            let tMs = samples[i].offsetMs
            let tSec = tMs / 1000.0
            let envelope: Double
            let az: Double
            if tMs <= holdMs {
                let u = min(1.0, max(0.0, tMs / holdMs))
                envelope = sin(.pi * pow(u, 0.72))
                // Sharp downward press impulse on touchdown, tiny positive rebound near release.
                az = zImpulseG * exp(-tSec / 0.022) * cos(omega * tSec * 0.5)
                    + (u > 0.7 ? abs(zImpulseG) * 0.25 * (u - 0.7) / 0.3 : 0.0)
            } else {
                let tailSec = (tMs - holdMs) / 1000.0
                let damp = exp(-tailSec / decayTau) * cos(omega * tailSec)
                let fade = max(0.0, 1.0 - tailSec / (Double(tailFrames) * tailDt / 1000.0))
                envelope = 0.18 * damp * fade
                az = abs(zImpulseG) * 0.28 * damp * fade
            }

            let roll = peakRoll * envelope
            let pitch = peakPitch * envelope
            let yaw = peakYaw * envelope

            let dt = i == 0 ? 0.0167 : max(0.004, tSec - prevT)
            let deg2rad = Double.pi / 180.0
            let isLastTail = i == samples.count - 1
            let noiseScale = isLastTail ? 0.0 : 1.0
            // Kinematically consistent rotation rates from angular derivatives + micro-noise.
            let gx = ((pitch - prevPitch) * deg2rad) / dt + rng.nextGaussian(sigma: 0.005 * noiseScale)
            let gy = ((roll - prevRoll) * deg2rad) / dt + rng.nextGaussian(sigma: 0.005 * noiseScale)
            let gz = ((yaw - prevYaw) * deg2rad) / dt + rng.nextGaussian(sigma: 0.003 * noiseScale)

            samples[i].hasIMU = true
            samples[i].rollDelta = isLastTail ? 0.0 : roll
            samples[i].pitchDelta = isLastTail ? 0.0 : pitch
            samples[i].yawDelta = isLastTail ? 0.0 : yaw
            samples[i].gyroX = isLastTail ? 0.0 : gx
            samples[i].gyroY = isLastTail ? 0.0 : gy
            samples[i].gyroZ = isLastTail ? 0.0 : gz
            samples[i].accelX = isLastTail ? 0.0 : normX * 0.008 * envelope + rng.nextGaussian(sigma: 0.002)
            samples[i].accelY = isLastTail ? 0.0 : -normY * 0.008 * envelope + rng.nextGaussian(sigma: 0.002)
            samples[i].accelZ = isLastTail ? 0.0 : az + rng.nextGaussian(sigma: 0.002)

            prevRoll = roll
            prevPitch = pitch
            prevYaw = yaw
            prevT = tSec
        }
    }

    private static func attachDoubleTapIMU(
        samples: inout [GuestTouchSample],
        firstEndIndex: Int,
        secondStartMs: Double,
        tapPoint: Point,
        bounds: Bounds,
        handedness: GuestHandedness,
        rng: inout GuestSplitMix64,
    ) {
        guard !samples.isEmpty, firstEndIndex >= 0, firstEndIndex < samples.count, let last = samples.last else { return }
        let hold1EndMs = samples[firstEndIndex].offsetMs
        let hold2EndMs = last.offsetMs
        let normX = (tapPoint.x / max(1.0, bounds.width)) * 2.0 - 1.0
        let normY = (tapPoint.y / max(1.0, bounds.height)) * 2.0 - 1.0
        let strength = rng.nextUniform(0.80, 1.30)
        let peakPitch = (-0.28 - 0.30 * (-normY)) * strength
        let peakRoll = (normX * 0.34 + (handedness == .right ? -0.10 : 0.10)) * strength
        let peakYaw = rng.nextGaussian(sigma: 0.08)
        let zImpulseG = -rng.nextUniform(0.025, 0.058) * strength

        let tailFrames = 5
        let tailDt = 16.67
        for step in 1 ... tailFrames {
            samples.append(GuestTouchSample(
                phase: -1, x: last.x, y: last.y, offsetMs: hold2EndMs + Double(step) * tailDt,
                majorRadius: 0, minorRadius: 0, pressure: 0, quality: 0, density: 0, irregularity: 0, twist: 0,
                edge: 0, hasIMU: true,
                rollDelta: 0, pitchDelta: 0, yawDelta: 0,
                gyroX: 0, gyroY: 0, gyroZ: 0, accelX: 0, accelY: 0, accelZ: 0,
            ))
        }

        let omega = 2.0 * .pi * rng.nextUniform(4.8, 6.8)
        let decayTau = rng.nextUniform(0.032, 0.048)
        let tailSpanSec = Double(tailFrames) * tailDt / 1000.0

        var prevRoll = 0.0, prevPitch = 0.0, prevYaw = 0.0, prevT = 0.0
        for i in 0 ..< samples.count {
            let tMs = samples[i].offsetMs
            let tSec = tMs / 1000.0
            let envelope: Double
            let az: Double
            if tMs <= hold1EndMs {
                let u = min(1.0, max(0.0, tMs / max(15.0, hold1EndMs)))
                envelope = sin(.pi * pow(u, 0.72))
                az = zImpulseG * exp(-tSec / 0.020)
            } else if tMs < secondStartMs {
                let gapSec = (tMs - hold1EndMs) / 1000.0
                envelope = 0.18 * exp(-gapSec / decayTau) * cos(omega * gapSec)
                az = abs(zImpulseG) * 0.20 * exp(-gapSec / decayTau)
            } else if tMs <= hold2EndMs {
                let relMs = tMs - secondStartMs
                let relSec = relMs / 1000.0
                let u = min(1.0, max(0.0, relMs / max(15.0, hold2EndMs - secondStartMs)))
                envelope = 1.08 * sin(.pi * pow(u, 0.70))
                az = zImpulseG * 1.08 * exp(-relSec / 0.020)
            } else {
                let tailSec = (tMs - hold2EndMs) / 1000.0
                let fade = max(0.0, 1.0 - tailSec / tailSpanSec)
                let damp = exp(-tailSec / decayTau) * cos(omega * tailSec) * fade
                envelope = 0.20 * damp
                az = abs(zImpulseG) * 0.25 * damp
            }

            let roll = peakRoll * envelope
            let pitch = peakPitch * envelope
            let yaw = peakYaw * envelope
            let dt = i == 0 ? 0.0167 : max(0.004, tSec - prevT)
            let deg2rad = Double.pi / 180.0
            let isLastTail = i == samples.count - 1
            let noise = isLastTail ? 0.0 : 1.0

            samples[i].hasIMU = true
            samples[i].rollDelta = isLastTail ? 0.0 : roll
            samples[i].pitchDelta = isLastTail ? 0.0 : pitch
            samples[i].yawDelta = isLastTail ? 0.0 : yaw
            samples[i].gyroX = isLastTail ? 0.0 : ((pitch - prevPitch) * deg2rad) / dt + rng.nextGaussian(sigma: 0.005 * noise)
            samples[i].gyroY = isLastTail ? 0.0 : ((roll - prevRoll) * deg2rad) / dt + rng.nextGaussian(sigma: 0.005 * noise)
            samples[i].gyroZ = isLastTail ? 0.0 : ((yaw - prevYaw) * deg2rad) / dt + rng.nextGaussian(sigma: 0.003 * noise)
            samples[i].accelX = isLastTail ? 0.0 : normX * 0.008 * envelope + rng.nextGaussian(sigma: 0.002)
            samples[i].accelY = isLastTail ? 0.0 : -normY * 0.008 * envelope + rng.nextGaussian(sigma: 0.002)
            samples[i].accelZ = isLastTail ? 0.0 : az + rng.nextGaussian(sigma: 0.002)

            prevRoll = roll; prevPitch = pitch; prevYaw = yaw; prevT = tSec
        }
    }

    private static func attachLongPressIMU(
        samples: inout [GuestTouchSample],
        pressPoint: Point,
        bounds: Bounds,
        handedness: GuestHandedness,
        rng: inout GuestSplitMix64,
    ) {
        guard let last = samples.last else { return }
        let holdMs = max(150.0, last.offsetMs)
        let normX = (pressPoint.x / max(1.0, bounds.width)) * 2.0 - 1.0
        let normY = (pressPoint.y / max(1.0, bounds.height)) * 2.0 - 1.0
        let sustainPitch = (-0.38 - 0.35 * (-normY)) * rng.nextUniform(0.8, 1.25)
        let sustainRoll = (normX * 0.42 + (handedness == .right ? -0.14 : 0.14)) * rng.nextUniform(0.8, 1.25)
        let sustainYaw = rng.nextGaussian(sigma: 0.10)
        let zImpulseG = -rng.nextUniform(0.025, 0.055)
        let breathFreq = rng.nextUniform(0.28, 0.45)
        let breathPhase = rng.nextUniform(0.0, 2.0 * .pi)

        let tailFrames = 6
        let tailDt = 16.67
        for step in 1 ... tailFrames {
            samples.append(GuestTouchSample(
                phase: -1, x: last.x, y: last.y, offsetMs: holdMs + Double(step) * tailDt,
                majorRadius: 0, minorRadius: 0, pressure: 0, quality: 0, density: 0, irregularity: 0, twist: 0,
                edge: 0, hasIMU: true,
                rollDelta: 0, pitchDelta: 0, yawDelta: 0,
                gyroX: 0, gyroY: 0, gyroZ: 0, accelX: 0, accelY: 0, accelZ: 0,
            ))
        }

        let omega = 2.0 * .pi * rng.nextUniform(4.0, 5.8)
        let decayTau = rng.nextUniform(0.036, 0.055)
        let tailSpanSec = Double(tailFrames) * tailDt / 1000.0
        var endRoll = 0.0, endPitch = 0.0, endYaw = 0.0
        var prevRoll = 0.0, prevPitch = 0.0, prevYaw = 0.0, prevT = 0.0

        for i in 0 ..< samples.count {
            let tMs = samples[i].offsetMs
            let tSec = tMs / 1000.0
            let roll: Double
            let pitch: Double
            let yaw: Double
            let az: Double
            if tMs <= holdMs {
                let ramp = min(1.0, tMs / 55.0)
                let breath = 0.14 * sin(2.0 * .pi * breathFreq * tSec + breathPhase)
                pitch = sustainPitch * ramp + breath
                roll = sustainRoll * ramp + 0.10 * cos(2.0 * .pi * breathFreq * tSec + breathPhase)
                yaw = sustainYaw * ramp + 0.05 * sin(2.0 * .pi * 0.7 * tSec + breathPhase)
                az = zImpulseG * exp(-tSec / 0.025)
                if tMs >= holdMs - 1e-6 {
                    endRoll = roll; endPitch = pitch; endYaw = yaw
                }
            } else {
                let tailSec = (tMs - holdMs) / 1000.0
                let fade = max(0.0, 1.0 - tailSec / tailSpanSec)
                let relax = exp(-tailSec / decayTau) * cos(omega * tailSec) * fade
                roll = endRoll * relax
                pitch = endPitch * relax
                yaw = endYaw * relax
                az = abs(zImpulseG) * 0.30 * relax
            }

            let dt = i == 0 ? 0.0167 : max(0.004, tSec - prevT)
            let deg2rad = Double.pi / 180.0
            let isLastTail = i == samples.count - 1
            let noise = isLastTail ? 0.0 : 1.0

            samples[i].hasIMU = true
            samples[i].rollDelta = isLastTail ? 0.0 : roll
            samples[i].pitchDelta = isLastTail ? 0.0 : pitch
            samples[i].yawDelta = isLastTail ? 0.0 : yaw
            samples[i].gyroX = isLastTail ? 0.0 : ((pitch - prevPitch) * deg2rad) / dt + rng.nextGaussian(sigma: 0.005 * noise)
            samples[i].gyroY = isLastTail ? 0.0 : ((roll - prevRoll) * deg2rad) / dt + rng.nextGaussian(sigma: 0.005 * noise)
            samples[i].gyroZ = isLastTail ? 0.0 : ((yaw - prevYaw) * deg2rad) / dt + rng.nextGaussian(sigma: 0.003 * noise)
            samples[i].accelX = isLastTail ? 0.0 : rng.nextGaussian(sigma: 0.003 * noise)
            samples[i].accelY = isLastTail ? 0.0 : rng.nextGaussian(sigma: 0.003 * noise)
            samples[i].accelZ = isLastTail ? 0.0 : az + rng.nextGaussian(sigma: 0.003 * noise)

            prevRoll = roll; prevPitch = pitch; prevYaw = yaw; prevT = tSec
        }
    }

    private static func attachSwipeIMU(
        samples: inout [GuestTouchSample],
        bounds: Bounds,
        handedness: GuestHandedness,
        rng: inout GuestSplitMix64,
    ) {
        guard samples.count >= 2, let first = samples.first, let last = samples.last else { return }
        let touchCount = samples.count
        let gestureMs = max(40.0, last.offsetMs)

        // Append ~100–135 ms damped ring-down tail (IMU-only frames with phase = -1).
        let tailFrames = 7
        let tailDt = 16.67
        for step in 1 ... tailFrames {
            samples.append(GuestTouchSample(
                phase: -1, x: last.x, y: last.y, offsetMs: last.offsetMs + Double(step) * tailDt,
                majorRadius: 0, minorRadius: 0, pressure: 0, quality: 0, density: 0, irregularity: 0, twist: 0,
                edge: 0, hasIMU: true,
                rollDelta: 0, pitchDelta: 0, yawDelta: 0,
                gyroX: 0, gyroY: 0, gyroZ: 0, accelX: 0, accelY: 0, accelZ: 0,
            ))
        }

        let breathFreq = rng.nextUniform(1.4, 2.6)
        let breathPhase = rng.nextUniform(0.0, 2.0 * .pi)
        let handSign: Double = handedness == .right ? 1.0 : -1.0
        let pitchGain = rng.nextUniform(0.65, 1.35)
        let rollGain = rng.nextUniform(0.45, 1.05)
        let pressImpulse = -rng.nextUniform(0.22, 0.55)
        let zImpulseG = -rng.nextUniform(0.018, 0.045)
        let dampTau = rng.nextUniform(0.038, 0.058)
        let dampOmega = 2.0 * .pi * rng.nextUniform(3.8, 5.8)
        let tailDurationSec = Double(tailFrames) * tailDt / 1000.0

        var endRoll = 0.0
        var endPitch = 0.0
        var endYaw = 0.0
        var prevRoll = 0.0
        var prevPitch = 0.0
        var prevYaw = 0.0
        var prevT = 0.0

        for i in 0 ..< samples.count {
            let tMs = samples[i].offsetMs
            let tSec = tMs / 1000.0
            let roll: Double
            let pitch: Double
            let yaw: Double
            var ax = 0.0
            var ay = 0.0
            var az = 0.0

            if i < touchCount {
                let u = min(1.0, max(0.0, tMs / gestureMs))
                let normDx = (samples[i].x - first.x) / max(1.0, bounds.width)
                let normDy = (samples[i].y - first.y) / max(1.0, bounds.height)
                let pressPulse = exp(-tSec / 0.035) * sin(.pi * min(1.0, tSec / 0.07))
                let breath = 0.14 * sin(2.0 * .pi * breathFreq * tSec + breathPhase)

                // Upward swipe (normDy < 0) tilts top slightly away (positive pitch delta);
                // horizontal swipe + thumb reach torque induces gentle roll and yaw.
                pitch = (-normDy * 1.45 * pitchGain) + pressImpulse * pressPulse + breath
                roll = (normDx * 1.30 * rollGain) + (handSign * 0.22 * sin(.pi * u)) + 0.10 * cos(2.0 * .pi * breathFreq * tSec + breathPhase)
                yaw = (normDx * 0.35 - normDy * 0.18 * handSign) * sin(.pi * u)

                // Tangential friction acceleration proportional to instantaneous screen velocity.
                if i > 0 {
                    let dt = max(0.004, tSec - prevT)
                    let vx = (samples[i].x - samples[i - 1].x) / max(1.0, bounds.width) / dt
                    let vy = (samples[i].y - samples[i - 1].y) / max(1.0, bounds.height) / dt
                    ax = max(-0.045, min(0.045, vx * 0.012))
                    ay = max(-0.045, min(0.045, -vy * 0.012))
                }
                az = zImpulseG * exp(-tSec / 0.025)
                if i == touchCount - 1 {
                    endRoll = roll
                    endPitch = pitch
                    endYaw = yaw
                    az += abs(zImpulseG) * 0.35 // subtle release rebound
                }
            } else {
                let tailSec = (tMs - gestureMs) / 1000.0
                let fade = max(0.0, 1.0 - tailSec / tailDurationSec)
                let relax = exp(-tailSec / dampTau) * cos(dampOmega * tailSec) * fade
                roll = endRoll * relax
                pitch = endPitch * relax
                yaw = endYaw * relax
                az = abs(zImpulseG) * 0.25 * relax
            }

            let dt = i == 0 ? 0.0167 : max(0.004, tSec - prevT)
            let deg2rad = Double.pi / 180.0
            let isLastTail = i == samples.count - 1
            let noiseScale = isLastTail ? 0.0 : 1.0
            let gx = ((pitch - prevPitch) * deg2rad) / dt + rng.nextGaussian(sigma: 0.006 * noiseScale)
            let gy = ((roll - prevRoll) * deg2rad) / dt + rng.nextGaussian(sigma: 0.006 * noiseScale)
            let gz = ((yaw - prevYaw) * deg2rad) / dt + rng.nextGaussian(sigma: 0.004 * noiseScale)

            samples[i].hasIMU = true
            samples[i].rollDelta = isLastTail ? 0.0 : roll
            samples[i].pitchDelta = isLastTail ? 0.0 : pitch
            samples[i].yawDelta = isLastTail ? 0.0 : yaw
            samples[i].gyroX = isLastTail ? 0.0 : gx
            samples[i].gyroY = isLastTail ? 0.0 : gy
            samples[i].gyroZ = isLastTail ? 0.0 : gz
            samples[i].accelX = isLastTail ? 0.0 : ax + rng.nextGaussian(sigma: 0.002)
            samples[i].accelY = isLastTail ? 0.0 : ay + rng.nextGaussian(sigma: 0.002)
            samples[i].accelZ = isLastTail ? 0.0 : az + rng.nextGaussian(sigma: 0.002)

            prevRoll = roll
            prevPitch = pitch
            prevYaw = yaw
            prevT = tSec
        }
    }
}
