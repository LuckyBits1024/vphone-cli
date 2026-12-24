import Foundation

nonisolated(unsafe) var failures = 0
nonisolated(unsafe) var checks = 0

func expect(_ condition: Bool, _ message: @autoclosure () -> String, line: Int = #line) {
    checks += 1
    if !condition {
        failures += 1
        print("FAIL line \(line): \(message())")
    }
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String = "", line: Int = #line) {
    expect(actual == expected, "\(message) expected \(expected), got \(actual)", line: line)
}

@main
enum HumanInputTests {
    static func main() {
        let bounds = GuestHumanInput.Bounds(width: 393, height: 852)

        // 1. Tap hold duration follows bounded log-normal distribution (not fixed 50/80ms) with lift-off drift & IMU tail.
        var holdDurations: [Double] = []
        for s in UInt64(1) ... 120 {
            let samples = GuestHumanInput.generateTap(
                at: .init(x: 200, y: 420), bounds: bounds, sampleHz: 60, coupleIMU: true, seed: s,
            )
            let touches = samples.filter { $0.phase >= 0 }
            let tail = samples.filter { $0.phase == -1 }
            expect(touches.count >= 3, "human tap has down, intermediate move(s) and up")
            expectEqual(touches.first?.phase ?? -9, 0, "tap starts with down")
            expectEqual(touches.last?.phase ?? -9, 3, "tap ends with up")
            expect(!tail.isEmpty, "coupled IMU appends damped recovery tail")
            let holdMs = touches.last!.offsetMs
            holdDurations.append(holdMs)
            expect(holdMs >= 45.0 && holdMs <= 135.0, "tap hold stays within [45, 135] ms: \(holdMs)")
            let prev = touches[touches.count - 2]
            let up = touches.last!
            expect(hypot(up.x - prev.x, up.y - prev.y) > 0.05, "tap up has non-zero lift-off drift")
            expect(prev.majorRadius > prev.minorRadius && prev.minorRadius > 0, "contact radius is elliptical during hold")
            expect(up.majorRadius == 0 && up.pressure == 0, "contact radius and pressure drop to 0 on up")
            let lastTail = tail.last!
            expect(lastTail.rollDelta == 0 && lastTail.pitchDelta == 0 && lastTail.gyroX == 0 && lastTail.accelZ == 0,
                   "IMU tail settles cleanly to zero")
        }
        let meanHold = holdDurations.reduce(0, +) / Double(holdDurations.count)
        let holdVariance = holdDurations.reduce(0) { $0 + ($1 - meanHold) * ($1 - meanHold) } / Double(holdDurations.count)
        expect(meanHold >= 65.0 && meanHold <= 90.0, "tap hold mean is human-like (~74ms), got \(meanHold)")
        expect(sqrt(holdVariance) >= 12.0, "tap hold duration varies naturally, std=\(sqrt(holdVariance))")

        // 2. Flick vs Drag velocity profiles, Bézier curvature, Fitts's Law scaling, and IMU kinematic consistency.
        let flick = GuestHumanInput.generateSwipe(
            from: .init(x: 200, y: 700), to: .init(x: 200, y: 220), bounds: bounds,
            profile: .flick, handedness: .right, sampleHz: 60, coupleIMU: true, seed: 42,
        )
        let flickAgain = GuestHumanInput.generateSwipe(
            from: .init(x: 200, y: 700), to: .init(x: 200, y: 220), bounds: bounds,
            profile: .flick, handedness: .right, sampleHz: 60, coupleIMU: true, seed: 42,
        )
        expectEqual(flick, flickAgain, "same seed reproduces exact trajectory")

        let flickTouch = flick.filter { $0.phase >= 0 }
        let flickTail = flick.filter { $0.phase == -1 }
        expect(flickTouch.count >= 8, "flick emits multi-frame trajectory")
        expectEqual(flickTouch.first?.phase ?? -9, 0, "flick starts with down")
        expectEqual(flickTouch.last?.phase ?? -9, 3, "flick ends with up")
        expect(flickTail.count >= 5, "flick appends damped IMU recovery tail")

        for i in 1 ..< flick.count {
            expect(flick[i].offsetMs > flick[i - 1].offsetMs, "timestamps strictly increase")
        }
        let avgDt60 = flickTouch.last!.offsetMs / Double(flickTouch.count - 1)
        expect(avgDt60 >= 12.0 && avgDt60 <= 21.0, "60Hz swipe averages ~16.7ms/frame, got \(avgDt60)")

        let flick120 = GuestHumanInput.generateSwipe(
            from: .init(x: 200, y: 700), to: .init(x: 200, y: 220), bounds: bounds,
            profile: .flick, sampleHz: 120, coupleIMU: false, seed: 42,
        )
        let avgDt120 = flick120.last!.offsetMs / Double(flick120.count - 1)
        expect(avgDt120 >= 6.5 && avgDt120 <= 11.0, "120Hz swipe averages ~8.3ms/frame, got \(avgDt120)")

        let maxLateral = flickTouch.map { abs($0.x - flickTouch.first!.x) }.max() ?? 0
        expect(maxLateral > 8.0, "swipe follows a curved arc, max lateral deviation=\(maxLateral)")

        func frameSpeeds(_ pts: [GuestTouchSample]) -> [Double] {
            (1 ..< pts.count).map { i in
                let dt = max(1.0, pts[i].offsetMs - pts[i - 1].offsetMs)
                return hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y) / dt
            }
        }
        let flickSpeeds = frameSpeeds(flickTouch)
        let flickPeak = flickSpeeds.max() ?? 1.0
        let flickRelease = flickSpeeds[max(0, flickSpeeds.count - 2)]
        expect(flickRelease / flickPeak >= 0.30, "flick keeps release velocity for scroll inertia: \(flickRelease / flickPeak)")

        let drag = GuestHumanInput.generateSwipe(
            from: .init(x: 60, y: 400), to: .init(x: 330, y: 400), bounds: bounds,
            profile: .drag, durationSeconds: 0.65, sampleHz: 60, coupleIMU: true, seed: 77,
        )
        let dragTouch = drag.filter { $0.phase >= 0 }
        let dragSpeeds = frameSpeeds(dragTouch)
        let dragPeak = dragSpeeds.max() ?? 1.0
        let dragEnd = dragSpeeds[max(0, dragSpeeds.count - 2)]
        expect(dragEnd / dragPeak < 0.25, "drag decelerates smoothly near target: \(dragEnd / dragPeak)")

        // Fitts's Law: longer swipes take longer on average than short swipes when duration omitted.
        var shortSum = 0.0, longSum = 0.0
        for s in UInt64(100) ..< 140 {
            let shortSwipe = GuestHumanInput.generateSwipe(
                from: .init(x: 200, y: 500), to: .init(x: 200, y: 420), bounds: bounds,
                profile: .flick, coupleIMU: false, seed: s,
            )
            let longSwipe = GuestHumanInput.generateSwipe(
                from: .init(x: 200, y: 760), to: .init(x: 200, y: 120), bounds: bounds,
                profile: .flick, coupleIMU: false, seed: s,
            )
            shortSum += shortSwipe.last!.offsetMs
            longSum += longSwipe.last!.offsetMs
        }
        expect(longSum > shortSum * 1.3, "Fitts's Law scales duration with distance")

        // Edge swipe anchors edge axis and carries edge flags.
        let edgeSwipe = GuestHumanInput.generateSwipe(
            from: .init(x: 0.5, y: 400), to: .init(x: 300, y: 400), bounds: bounds,
            profile: .flick, edge: 8, coupleIMU: false, seed: 9,
        )
        expect(edgeSwipe.first!.x <= 1.0 && edgeSwipe.first!.edge == 8, "left-edge swipe anchors start X and preserves edge mask")

        // IMU kinematic consistency: upward flick drives pitch delta, matching gyroX and Z impulse.
        let maxPitch = flick.map { abs($0.pitchDelta) }.max() ?? 0
        let maxGyroX = flick.map { abs($0.gyroX) }.max() ?? 0
        let minAccelZ = flick.map(\.accelZ).min() ?? 0
        expect(maxPitch > 0.3 && maxGyroX > 0.05 && minAccelZ < -0.01, "swipe couples realistic pitch, gyro and Z-impulse")

        // 3. Multi-point human drag preserves hold phase and waypoints.
        let multiDrag = GuestHumanInput.generateDrag(
            points: [.init(x: 80, y: 600), .init(x: 200, y: 400), .init(x: 320, y: 250)],
            bounds: bounds, seconds: 0.4, holdSeconds: 0.25, sampleHz: 60, coupleIMU: true, seed: 55,
        )
        let multiTouch = multiDrag.filter { $0.phase >= 0 }
        expect(multiTouch.last!.offsetMs >= 600.0, "multi-point drag includes hold + move duration")
        expectEqual(multiTouch.first?.phase ?? -9, 0, "drag starts with down")
        expectEqual(multiTouch.last?.phase ?? -9, 3, "drag ends with up")

        // 4. Profile store validation and macro-rhythm pacing distribution.
        let store = GuestHumanProfileStore()
        expect(!store.snapshot().enabled, "profile defaults to disabled for backwards compatibility")
        do {
            let updated = try store.update(from: [
                "enabled": true, "swipe_profile": "flick", "handedness": "left",
                "sample_hz": 120, "imu": true, "jitter": 1.2,
                "pacing": true, "min_interval_ms": 200, "max_interval_ms": 800, "pause_probability": 0.15,
            ])
            expect(updated.enabled && updated.swipeProfile == .flick && updated.handedness == .left && updated.sampleHz == 120,
                   "profile update persists valid fields")
        } catch {
            expect(false, "valid profile update threw \(error)")
        }
        for bad: [String: Any] in [
            ["sample_hz": 90], ["jitter": 3.0], ["handedness": "both"], ["swipe_profile": "linear"],
            ["min_interval_ms": 1000, "max_interval_ms": 500], ["pause_probability": 0.8],
        ] {
            do { _ = try store.update(from: bad); expect(false, "invalid profile accepted: \(bad)") } catch {}
        }
        store.markActionCompleted(nowUptime: 100.0)
        var rng = GuestSplitMix64(seed: 12345)
        var delays: [Double] = []
        var sawReadingPause = false
        for _ in 0 ..< 200 {
            let d = store.computePacingDelayMs(nowUptime: 100.01, rng: &rng)
            delays.append(d)
            if d > 850.0 { sawReadingPause = true }
        }
        expect(delays.min()! >= 180.0, "immediate next call enforces min pacing interval")
        expect(sawReadingPause, "macro-rhythm pacing occasionally inserts longer reading pauses")
        expectEqual(store.computePacingDelayMs(nowUptime: 120.0, rng: &rng), 0.0, "long elapsed gap needs no extra sleep")

        // 5. 4-orientation digitizer mapping matches PointGeometryTests contract.
        let landLeft = GuestDigitizerGeometry(width: 951, height: 669, referenceWidth: 669, referenceHeight: 951, orientation: 90)
        let mapped = landLeft.toNormalized(.init(x: 900, y: 300))
        expect(abs(mapped.x - 300.0 / 669.0) < 1e-9 && abs(mapped.y - 51.0 / 951.0) < 1e-9,
               "landscape-left point-to-digitizer mapping matches PointGeometryTests")
        let portrait = GuestDigitizerGeometry(width: 393, height: 852, referenceWidth: 393, referenceHeight: 852, orientation: 0)
        let mappedP = portrait.toNormalized(.init(x: 196.5, y: 426.0))
        expect(abs(mappedP.x - 0.5) < 1e-9 && abs(mappedP.y - 0.5) < 1e-9, "portrait center maps to (0.5, 0.5)")

        // 6. Idle IMU resting pose fields validate strictly in profile store.
        do {
            let pose = try store.update(from: ["idle_imu": true, "base_roll": 3.5, "base_pitch": 48.0, "base_yaw": -12.0])
            expect(pose.idleIMU && pose.baseRoll == 3.5 && pose.basePitch == 48.0 && pose.baseYaw == -12.0,
                   "idle IMU pose updates cleanly")
        } catch {
            expect(false, "valid idle IMU pose threw \(error)")
        }
        for badPose: [String: Any] in [
            ["idle_imu": "yes"], ["base_pitch": 95.0], ["base_roll": -190.0], ["base_yaw": 200.0],
        ] {
            do { _ = try store.update(from: badPose); expect(false, "invalid idle IMU pose accepted: \(badPose)") } catch {}
        }

        // 7. Human double_tap: two distinct taps, organic inter-tap gap, bounded second-tap scatter, dual IMU impulses.
        let dtap = GuestHumanInput.generateDoubleTap(
            at: .init(x: 200, y: 420), bounds: bounds, sampleHz: 60, coupleIMU: true, seed: 303,
        )
        let dtapDowns = dtap.filter { $0.phase == 0 }
        let dtapUps = dtap.filter { $0.phase == 3 }
        let dtapTail = dtap.filter { $0.phase == -1 }
        expectEqual(dtapDowns.count, 2, "double_tap has two down events")
        expectEqual(dtapUps.count, 2, "double_tap has two up events")
        expect(!dtapTail.isEmpty, "double_tap appends IMU recovery tail")
        let gapMs = dtapDowns[1].offsetMs - dtapUps[0].offsetMs
        expect(gapMs >= 60.0 && gapMs <= 190.0, "double_tap air gap is realistic (got \(gapMs) ms)")
        let scatter = hypot(dtapDowns[1].x - dtapDowns[0].x, dtapDowns[1].y - dtapDowns[0].y)
        expect(scatter > 0.01 && scatter <= 14.0, "double_tap second tap has subtle realistic scatter (got \(scatter) pt)")
        expect(dtapTail.last!.pitchDelta == 0 && dtapTail.last!.gyroX == 0, "double_tap IMU tail settles to zero")

        // 8. Human long_press: stays above trigger threshold, bounded micro-tremor < 10pt, sustained IMU, capped frame count.
        let lpress = GuestHumanInput.generateLongPress(
            at: .init(x: 190, y: 450), bounds: bounds, seconds: 0.8, sampleHz: 60, coupleIMU: true, seed: 404,
        )
        let lpTouch = lpress.filter { $0.phase >= 0 }
        let lpTail = lpress.filter { $0.phase == -1 }
        expect(lpTouch.count >= 25, "long_press emits sustained hold frames")
        expect(lpTouch.last!.offsetMs >= 720.0 && lpTouch.last!.offsetMs <= 920.0, "long_press duration matches ~0.8s organically")
        let lpAnchor = lpTouch.first!
        let lpMaxMove = lpTouch.dropLast().map { hypot($0.x - lpAnchor.x, $0.y - lpAnchor.y) }.max() ?? 0
        expect(lpMaxMove > 0.2 && lpMaxMove < 6.0, "long_press micro-tremor moves organically while staying inside allowableMovement: \(lpMaxMove)")
        expect(!lpTail.isEmpty && lpTail.last!.pitchDelta == 0, "long_press IMU tail settles to zero")
        let longCap = GuestHumanInput.generateLongPress(
            at: .init(x: 190, y: 450), bounds: bounds, seconds: 25.0, sampleHz: 120, coupleIMU: false, seed: 405,
        )
        expect(longCap.count <= 3000, "very long press safely caps total samples: \(longCap.count)")

        // 9. Human typing plan: preserves exact text, varies rhythm, faster repeats vs boundaries, left/right IMU roll.
        let sampleText = "Hello World!! 2026"
        let plan = GuestHumanInput.generateTypingPlan(for: sampleText, coupleIMU: true, seed: 505)
        expectEqual(plan.map(\.character).joined(), sampleText, "typing plan preserves exact characters")
        expectEqual(plan.last?.delayAfterMs ?? -1, 0.0, "last typed character has zero trailing delay")
        let nonFinalDelays = plan.dropLast().map(\.delayAfterMs)
        let meanType = nonFinalDelays.reduce(0, +) / Double(nonFinalDelays.count)
        let varType = nonFinalDelays.reduce(0) { $0 + ($1 - meanType) * ($1 - meanType) } / Double(nonFinalDelays.count)
        expect(sqrt(varType) > 12.0, "typing rhythm varies organically, std=\(sqrt(varType))")
        var repeatSum = 0.0, boundarySum = 0.0
        for s in UInt64(1) ... 80 {
            let pRep = GuestHumanInput.generateTypingPlan(for: "ll", baseDelayMs: 90, coupleIMU: false, seed: s)
            let pBnd = GuestHumanInput.generateTypingPlan(for: "a B", baseDelayMs: 90, coupleIMU: false, seed: s)
            repeatSum += pRep[0].delayAfterMs
            boundarySum += pBnd[1].delayAfterMs
        }
        expect(boundarySum > repeatSum * 1.4, "word/case boundaries take longer than same-key repeats")
        let lrPlan = GuestHumanInput.generateTypingPlan(for: "al", coupleIMU: true, seed: 606)
        expect(lrPlan[0].rollDelta < 0 && lrPlan[1].rollDelta > 0, "left/right QWERTY keys produce opposite roll torque")
        expect(lrPlan[0].accelZ < -0.01 && lrPlan[1].accelZ < -0.01, "typing keys emit crisp downward Z-impulse")

        // 10. Profile persistence: default-on on iOS boot, atomic save on write, no write on read, corrupt fallback.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vphone-human-profile-test-\(UUID().uuidString)", isDirectory: true)
        let profileURL = tempDir.appendingPathComponent("human-input.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let persistedStore = GuestHumanProfileStore(storageURL: profileURL)
        let bootedDefault = persistedStore.loadPersisted(defaultEnabled: true)
        expect(bootedDefault.enabled && bootedDefault.idleIMU && bootedDefault.imu && !bootedDefault.pacing,
               "iOS startup default enables human input + idle IMU without pacing")
        expect(!FileManager.default.fileExists(atPath: profileURL.path), "startup default does not touch disk until mutated")
        do {
            _ = try persistedStore.update(from: [:])
            expect(!FileManager.default.fileExists(atPath: profileURL.path), "read-only update does not write disk")
            let saved = try persistedStore.update(from: [
                "enabled": false, "handedness": "left", "base_pitch": 44.5, "pacing": true,
            ])
            expect(!saved.enabled && saved.handedness == .left && saved.basePitch == 44.5 && saved.pacing,
                   "mutating update returns persisted values")
            expect(FileManager.default.fileExists(atPath: profileURL.path), "mutating update persists JSON to disk")
        } catch {
            expect(false, "persisted store update failed: \(error)")
        }
        let reloadedStore = GuestHumanProfileStore(storageURL: profileURL)
        let reloaded = reloadedStore.loadPersisted(defaultEnabled: true)
        expect(!reloaded.enabled && reloaded.handedness == .left && reloaded.basePitch == 44.5 && reloaded.pacing,
               "fresh store restores persisted settings over startup default")

        // Corrupt JSON on disk falls back gracefully to defaultEnabled.
        try? Data("{not-valid-json".utf8).write(to: profileURL, options: .atomic)
        let fallbackStore = GuestHumanProfileStore(storageURL: profileURL)
        let fallback = fallbackStore.loadPersisted(defaultEnabled: true)
        expect(fallback.enabled && fallback.handedness == .right && fallback.basePitch == 52.0,
               "corrupt persisted file falls back cleanly to defaults")

        print("Human input tests: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
