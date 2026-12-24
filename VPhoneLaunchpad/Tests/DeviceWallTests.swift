import AppKit
import Foundation
import VPhoneCoreKit
import VPhoneExternalAccessKit

@main
struct DeviceWallTests {
    static var failures = 0

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        if !condition() {
            FileHandle.standardError.write(Data("FAIL [line \(line)]: \(message)\n".utf8))
            failures += 1
        }
    }

    static func main() async {
        testFramePacer()
        testResourceGuard()
        await testBootQueue()
        testSyncController()
        testScreenProtocolParsing()
        testCoordinateNormalization()
        testSharedFrameHeaderABI()
        testAPIListenParser()
        testWallCLICommandParsing()

        if failures > 0 {
            FileHandle.standardError.write(Data("DeviceWallTests: \(failures) failure(s)\n".utf8))
            exit(1)
        }
        print("DeviceWallTests: all passed")
    }

    // MARK: - 1. Frame Pacer

    static func testFramePacer() {
        let pacer = VPhoneWallFramePacer()
        let m1 = VPhoneLaunchpadMachinePath(libraryRoot: "/tmp/lib", name: "phone-1")
        let m2 = VPhoneLaunchpadMachinePath(libraryRoot: "/tmp/lib", name: "phone-2")
        pacer.setTrackedMachines([m1, m2])
        pacer.setVisibleCards([m1])

        // Wall view inactive -> suspended
        expect(pacer.profile(for: m1).isSuspended, "inactive wall must suspend visible card")

        // Wall active -> visible gets idle, offscreen stays suspended
        pacer.isWallViewActive = true
        expect(pacer.profile(for: m1).priority == .visibleIdle, "visible card should be visibleIdle")
        expect(pacer.profile(for: m1).fps == 12, "default idle fps should be 12")
        expect(pacer.profile(for: m2).isSuspended, "offscreen card should remain suspended")

        // Hover -> active 30fps
        pacer.setHovered(m1)
        expect(pacer.profile(for: m1).priority == .active, "hovered card should be active")
        expect(pacer.profile(for: m1).fps == 30, "hovered card should be 30fps")

        // Interacting -> focused 60fps
        pacer.setInteracting([m1])
        expect(pacer.profile(for: m1).priority == .focused, "interacting card should be focused")
        expect(pacer.profile(for: m1).fps == 60, "interacting card should be 60fps")
        pacer.setInteracting([])

        // Focus window overrides even when wall view switches back to list
        pacer.isWallViewActive = false
        pacer.setFocusWindowOpen(true, for: m2)
        expect(pacer.profile(for: m2).priority == .focused, "focus window stays 60fps in list mode")

        // Paused overrides focus window
        pacer.setPausedMachines([m2])
        expect(pacer.profile(for: m2).isSuspended, "paused machine must suspend stream")
        pacer.setPausedMachines([])

        // Screen sleep suspends everything
        pacer.isScreenAsleep = true
        expect(pacer.profile(for: m2).isSuspended, "sleep must suspend focus window")
        pacer.isScreenAsleep = false
        expect(pacer.profile(for: m2).priority == .focused, "wake restores focus window")
    }

    // MARK: - 2. Resource Guard

    static func makeMachine(name: String, memoryMB: Int) -> VPhoneLaunchpadMachine {
        let json = """
        {
          "name": "\(name)",
          "cpuCount": 8,
          "memoryMB": \(memoryMB),
          "diskSizeBytes": 68719476736,
          "network": { "mode": "nat", "macAddress": "02:00:00:00:00:01" }
        }
        """
        var decoded = try! JSONDecoder().decode(VPhoneLaunchpadMachine.self, from: Data(json.utf8))
        decoded.libraryRoot = "/tmp/test-lib"
        return decoded
    }

    static func testResourceGuard() {
        let guardObj = VPhoneWallResourceGuard(hostTotalMB: 32768)
        guardObj.reservedHostMB = 8192 // budget = 24576 MB
        expect(guardObj.budgetMB == 24576, "budget should be 24576 MB")

        let m1 = makeMachine(name: "p1", memoryMB: 8192)
        let m2 = makeMachine(name: "p2", memoryMB: 8192)
        let m3 = makeMachine(name: "p3", memoryMB: 8192)
        let machines = [m1, m2, m3]

        // 1 machine = 8592 MB -> allow
        let d1 = guardObj.evaluateStart(adding: [m1.path], machines: machines, activePaths: [], telemetry: [:])
        if case .allow = d1 {} else { expect(false, "1 VM should be allowed, got \(d1)") }

        // With balloon telemetry (4096 MB) on m1 + m2 + starting m3 (8592) = 4496+4496+8592 = 17584 <= 80% of 24576 (19660)
        var tel: [VPhoneLaunchpadMachinePath: VPhoneWallTelemetry] = [:]
        var t = VPhoneWallTelemetry()
        t.currentMemoryMB = 4096
        tel[m1.path] = t
        tel[m2.path] = t
        let d2 = guardObj.evaluateStart(adding: [m3.path], machines: machines, activePaths: [m1.path, m2.path], telemetry: tel)
        if case .allow = d2 {} else { expect(false, "balloon-reduced 3 VMs should allow, got \(d2)") }

        // Without balloon: 3 * 8592 = 25776 > 24576 -> block
        let d3 = guardObj.evaluateStart(adding: [m3.path], machines: machines, activePaths: [m1.path, m2.path], telemetry: [:])
        if case let .block(projected, budget, top) = d3 {
            expect(projected == 25776, "projected should be 25776, got \(projected)")
            expect(budget == 24576, "budget should be 24576")
            expect(top.count == 2, "topConsumers should list 2 active VMs")
        } else {
            expect(false, "3 unballooned 8GB VMs on 24GB budget should block, got \(d3)")
        }
    }

    // MARK: - 3. Boot Queue

    static func testBootQueue() async {
        let queue = VPhoneWallBootQueue(maxConcurrent: 2)
        var active = 0
        var maxObserved = 0
        var completedOrder: [String] = []

        let m1 = VPhoneLaunchpadMachinePath(libraryRoot: "/tmp/lib", name: "m1")
        let m2 = VPhoneLaunchpadMachinePath(libraryRoot: "/tmp/lib", name: "m2")
        let m3 = VPhoneLaunchpadMachinePath(libraryRoot: "/tmp/lib", name: "m3")
        let m4 = VPhoneLaunchpadMachinePath(libraryRoot: "/tmp/lib", name: "m4")

        queue.bootHandler = { path, reportStage in
            active += 1
            if active > maxObserved { maxObserved = active }
            reportStage("Booting \(path.name)")
            try? await Task.sleep(for: .milliseconds(40))
            active -= 1
            completedOrder.append(path.name)
            return path.name != "m2" // simulate m2 failing; queue must still advance to m3/m4
        }

        async let r1 = queue.enqueueAndWait(m1)
        async let r2 = queue.enqueueAndWait(m2)
        async let r3 = queue.enqueueAndWait(m3)
        async let r4 = queue.enqueueAndWait(m4)
        let results = await [r1, r2, r3, r4]

        expect(maxObserved <= 2, "max concurrent boots must not exceed 2, saw \(maxObserved)")
        expect(results == [true, false, true, true], "boot queue results mismatch: \(results)")
        expect(completedOrder.count == 4, "all 4 boots should finish even when m2 fails")
    }

    // MARK: - 4. Sync Controller

    static func testSyncController() {
        let sync = VPhoneWallSyncController()
        let m1 = VPhoneLaunchpadMachinePath(libraryRoot: "/tmp/lib", name: "p1")
        let m2 = VPhoneLaunchpadMachinePath(libraryRoot: "/tmp/lib", name: "p2")
        let m3 = VPhoneLaunchpadMachinePath(libraryRoot: "/tmp/lib", name: "p3")

        sync.selectAll([m1, m2, m3])
        // Sync off -> only origin
        let offTargets = sync.resolvedTargets(origin: m1, eligibleRunning: [m1, m2, m3])
        expect(offTargets == [m1], "with sync off, only origin should receive input")

        // Sync on, m3 paused (excluded from eligibleRunning) -> m1 and m2
        sync.isSyncEnabled = true
        let onTargets = sync.resolvedTargets(origin: m1, eligibleRunning: [m1, m2])
        expect(onTargets == [m1, m2], "with sync on, eligible selected targets should receive input")

        // Operating an unselected machine while sync is on -> only that machine
        sync.setSelected(false, for: m2)
        let nonSelected = sync.resolvedTargets(origin: m2, eligibleRunning: [m1, m2])
        expect(nonSelected == [m2], "operating unselected machine must not broadcast")
    }

    // MARK: - 5. Screen Protocol Parsing

    static func testScreenProtocolParsing() {
        let req = VPhoneWallScreenClient.encodeRequest(id: 7, codec: .hevc, profile: .focused, key: true)
        expect(req.contains("\"id\":7"), "encoded request should have id 7")
        expect(req.contains("\"box\":[1280,2560]"), "encoded request should have focused box")
        expect(req.contains("\"key\":true"), "encoded request should have key true")

        let hdrJSON = Data(#"{"id":7,"status":"frame","session":2,"codec":"hevc","key":true,"width":640,"height":1280,"sourceWidth":1179,"sourceHeight":2556}"#.utf8)
        let payload = Data([0x00, 0x00, 0x00, 0x02, 0xAA, 0xBB])
        var lenLE = UInt32(hdrJSON.count).littleEndian
        var packet = Data(bytes: &lenLE, count: 4)
        packet.append(hdrJSON)
        packet.append(payload)

        let parsed = VPhoneWallScreenClient.parseBinaryFrame(packet)
        expect(parsed != nil, "binary frame should parse")
        expect(parsed?.status == "frame", "status should be frame")
        expect(parsed?.session == 2, "session should be 2")
        expect(parsed?.sourceWidth == 1179 && parsed?.sourceHeight == 2556, "source dimensions mismatch")
        expect(parsed?.payload == payload, "payload bytes mismatch")
    }

    // MARK: - 6. Coordinate Normalization

    static func testCoordinateNormalization() {
        let container = NSRect(x: 0, y: 0, width: 400, height: 400)
        let video = VPhoneWallDisplayView.aspectFitRect(sourceSize: CGSize(width: 200, height: 400), in: container)
        expect(abs(video.origin.x - 100) < 0.01 && abs(video.width - 200) < 0.01, "aspectFitRect should center horizontally")

        // Point inside letterbox -> nil
        expect(VPhoneWallDisplayView.normalizePoint(NSPoint(x: 50, y: 200), in: video) == nil, "letterbox click must be ignored")
        // Top-left in AppKit (x=100, y=400) -> (0, 0) in iOS
        let topLeft = VPhoneWallDisplayView.normalizePoint(NSPoint(x: 100, y: 399.999), in: video)
        expect(topLeft != nil && abs(topLeft!.x - 0.0) < 0.01 && abs(topLeft!.y - 0.0) < 0.01, "top-left normalization mismatch")
        // Center -> (0.5, 0.5), no edge
        let center = VPhoneWallDisplayView.normalizePoint(NSPoint(x: 200, y: 200), in: video)
        expect(center != nil && abs(center!.x - 0.5) < 0.01 && abs(center!.y - 0.5) < 0.01, "center normalization mismatch")
        expect(VPhoneWallDisplayView.hitTestEdge(NSPoint(x: 200, y: 200), in: video) == 0, "center touch should have edge 0")
        expect(VPhoneWallDisplayView.hitTestEdge(NSPoint(x: 200, y: 6), in: video) == 2, "bottom edge should report edge 2")
        expect(VPhoneWallDisplayView.hitTestEdge(NSPoint(x: 200, y: 394), in: video) == 1, "top edge should report edge 1")
        expect(VPhoneWallDisplayView.hitTestEdge(NSPoint(x: 104, y: 200), in: video) == 8, "left edge should report edge 8")
        expect(VPhoneWallDisplayView.hitTestEdge(NSPoint(x: 296, y: 200), in: video) == 4, "right edge should report edge 4")
    }

    // MARK: - 7. Shared Frame Header ABI

    static func testSharedFrameHeaderABI() {
        var buffer = [UInt8](repeating: 0, count: VPhoneSharedFrameABI.headerSize)
        buffer.withUnsafeMutableBytes { ptr in
            ptr.storeBytes(of: VPhoneSharedFrameABI.magic, toByteOffset: VPhoneSharedFrameHeader.offsetMagic, as: UInt32.self)
            ptr.storeBytes(of: VPhoneSharedFrameABI.version, toByteOffset: VPhoneSharedFrameHeader.offsetVersion, as: UInt32.self)
            ptr.storeBytes(of: UInt32(3), toByteOffset: VPhoneSharedFrameHeader.offsetGeneration, as: UInt32.self)
            ptr.storeBytes(of: VPhoneSharedFrameABI.flagActive | VPhoneSharedFrameABI.flagResizeRequired, toByteOffset: VPhoneSharedFrameHeader.offsetStateFlags, as: UInt32.self)
            ptr.storeBytes(of: UInt64(99), toByteOffset: VPhoneSharedFrameHeader.offsetFrameSeq, as: UInt64.self)
            ptr.storeBytes(of: UInt32(2), toByteOffset: VPhoneSharedFrameHeader.offsetFrontIndex, as: UInt32.self)
            ptr.storeBytes(of: UInt32(1179), toByteOffset: VPhoneSharedFrameHeader.offsetWidth, as: UInt32.self)
            ptr.storeBytes(of: UInt32(2556), toByteOffset: VPhoneSharedFrameHeader.offsetHeight, as: UInt32.self)
            ptr.storeBytes(of: UInt32(VPhoneSharedFrameABI.alignedBytesPerRow(width: 1179)), toByteOffset: VPhoneSharedFrameHeader.offsetBytesPerRow, as: UInt32.self)
            ptr.storeBytes(of: VPhoneSharedFrameABI.pixelFormatBGRA8Unorm, toByteOffset: VPhoneSharedFrameHeader.offsetPixelFormat, as: UInt32.self)
            ptr.storeBytes(of: UInt64(16384), toByteOffset: VPhoneSharedFrameHeader.offsetSlot0, as: UInt64.self)

            let parsed = VPhoneSharedFrameHeader.read(from: ptr.baseAddress!)
            expect(parsed != nil, "shared frame header should decode")
            expect(parsed?.generation == 3, "generation mismatch")
            expect(parsed?.frameSeq == 99, "frameSeq mismatch")
            expect(parsed?.frontIndex == 2, "frontIndex mismatch")
            expect(parsed?.isResizeRequired == true, "resize flag mismatch")
            expect(parsed?.isClosed == false, "closed flag should be false")
            expect(parsed?.slotOffset0 == 16384, "slotOffset0 mismatch")
        }
    }

    // MARK: - 8. API Listen Parser

    static func testAPIListenParser() {
        let valid = VPhoneWallEndpoint.parseAPIListenURL(in: "[api] HTTP/WebSocket API: http://127.0.0.1:54321")
        expect(valid?.port == 54321, "should parse loopback port 54321")
        if let valid {
            let client = VPhoneAPIClient(baseURL: valid, token: "deadbeef")
            do {
                let ws = try client.openWebSocket()
                Task { await ws.close() }
            } catch {
                expect(false, "openWebSocket must succeed for root loopback URL without trailing slash: \(error)")
            }
        }
        let nonLoopback = VPhoneWallEndpoint.parseAPIListenURL(in: "[api] HTTP/WebSocket API: http://0.0.0.0:8765")
        expect(nonLoopback == nil, "must reject non-loopback API URL")
    }

    // MARK: - 9. Multi-Machine Wall CLI Parsing

    static func testWallCLICommandParsing() {
        var fg = false
        let startReq = try? VPhoneLaunchpadControlRequest.parse(["wall", "start", "--targets", "p1,p2", "--wait", "--force"], foreground: &fg)
        expect(startReq?.command == "wall.start", "wall start command name")
        expect(startReq?.option("targets") == "p1,p2", "wall start targets")
        expect(startReq?.flag("wait") == true && startReq?.flag("force") == true, "wall start flags")

        let tapReq = try? VPhoneLaunchpadControlRequest.parse(["wall", "tap", "--selected", "--x", "0.5", "--y", "0.25", "--profile", "human", "--jitter", "0.8", "--stagger-ms", "120"], foreground: &fg)
        expect(tapReq?.command == "wall.tap", "wall tap command name")
        expect(tapReq?.flag("selected") == true, "wall tap --selected")
        expect(tapReq?.option("x") == "0.5" && tapReq?.option("y") == "0.25", "wall tap coords")
        expect(tapReq?.option("profile") == "human" && tapReq?.option("jitter") == "0.8" && tapReq?.option("stagger-ms") == "120", "wall tap human options")

        let dtapReq = try? VPhoneLaunchpadControlRequest.parse(["wall", "double-tap", "--all", "--x", "0.5", "--y", "0.5", "--interval", "0.12"], foreground: &fg)
        expect(dtapReq?.command == "wall.double-tap" && dtapReq?.option("interval") == "0.12", "wall double-tap options")

        let lpReq = try? VPhoneLaunchpadControlRequest.parse(["wall", "long-press", "--all", "--x", "0.5", "--y", "0.5", "--seconds", "1.5"], foreground: &fg)
        expect(lpReq?.command == "wall.long-press" && lpReq?.option("seconds") == "1.5", "wall long-press options")

        let swipeReq = try? VPhoneLaunchpadControlRequest.parse(["wall", "swipe", "--all", "--from", "0.5,0.8", "--to", "0.5,0.2", "--ms", "300", "--profile", "flick", "--handedness", "left", "--edge", "2", "--no-imu"], foreground: &fg)
        expect(swipeReq?.command == "wall.swipe", "wall swipe command name")
        expect(swipeReq?.option("from") == "0.5,0.8" && swipeReq?.option("to") == "0.5,0.2", "wall swipe coords")
        expect(swipeReq?.option("profile") == "flick" && swipeReq?.option("handedness") == "left" && swipeReq?.option("edge") == "2" && swipeReq?.flag("no-imu") == true, "wall swipe human options")

        let typeReq = try? VPhoneLaunchpadControlRequest.parse(["wall", "type", "hello world", "--all", "--jitter", "0.6"], foreground: &fg)
        expect(typeReq?.command == "wall.type" && typeReq?.arguments == ["hello world"] && typeReq?.option("jitter") == "0.6", "wall type options")

        let hpReq = try? VPhoneLaunchpadControlRequest.parse(["wall", "human-profile", "--all", "--enabled", "true", "--swipe-profile", "human", "--imu", "true", "--jitter", "1.0"], foreground: &fg)
        expect(hpReq?.command == "wall.human-profile" && hpReq?.option("enabled") == "true" && hpReq?.option("swipe-profile") == "human", "wall human-profile options")

        let ipaReq = try? VPhoneLaunchpadControlRequest.parse(["wall", "install-ipa", "/tmp/demo.ipa", "--targets", "p1,p2", "--launch"], foreground: &fg)
        expect(ipaReq?.command == "wall.install-ipa", "wall install-ipa command name")
        expect(ipaReq?.arguments == ["/tmp/demo.ipa"], "wall install-ipa path")
        expect(ipaReq?.flag("launch") == true, "wall install-ipa --launch")

        let snapReq = try? VPhoneLaunchpadControlRequest.parse(["wall", "snapshot-revert", "--all", "--name", "clean", "--restart"], foreground: &fg)
        expect(snapReq?.command == "wall.snapshot-revert", "wall snapshot-revert command name")
        expect(snapReq?.option("name") == "clean" && snapReq?.flag("restart") == true, "wall snapshot-revert options")
    }
}
