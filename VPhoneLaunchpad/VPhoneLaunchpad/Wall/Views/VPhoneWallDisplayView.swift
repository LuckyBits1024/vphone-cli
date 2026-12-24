import AppKit
import AVFoundation
import CoreMedia
import Metal
import QuartzCore

/// Renders a running VM's live screen (zero-copy `CAMetalLayer` when UMA
/// shared memory attaches, or `AVSampleBufferDisplayLayer` over `/v1/host/screen`)
/// and converts mouse/trackpad/keyboard/drop events into normalized guest input.
final class VPhoneWallDisplayView: NSView {
    private enum RenderBackend {
        case sampleBuffer
        case metalZeroCopy
    }

    var onTouchBegin: ((VPhoneWallNormalizedPoint, Int) -> Void)?
    var onTouchMove: ((VPhoneWallNormalizedPoint) -> Void)?
    var onTouchEnd: ((VPhoneWallNormalizedPoint) -> Void)?
    var onScroll: ((String, Double, Double, VPhoneWallNormalizedPoint) -> Void)?
    var onKeyEvent: ((NSEvent) -> Void)?
    var onPasteText: ((String) -> Void)?
    var onDoubleClick: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?
    var onDropIPA: ((URL) -> Void)?
    var onMetrics: ((Double, Int, Int, VPhoneWallTelemetry.FrameTransport) -> Void)?

    var acceptsKeyboardInput = false
    var isInteractionEnabled = true

    private let sampleLayer = AVSampleBufferDisplayLayer()
    private let metalLayer = CAMetalLayer()
    private let rippleLayer = CAShapeLayer()
    private let metalDevice: (any MTLDevice)? = MTLCreateSystemDefaultDevice()
    private lazy var metalQueue: (any MTLCommandQueue)? = metalDevice?.makeCommandQueue()

    private var backend: RenderBackend = .sampleBuffer
    private var endpoint: VPhoneWallEndpoint?
    private var screenClient: VPhoneWallScreenClient?
    private var sharedClient: VPhoneWallSharedFrameClient?
    private var currentProfile: VPhoneWallStreamProfile = .suspended
    private var sourceSize = CGSize(width: 1179, height: 2556)
    private var isDraggingTouch = false
    private var scrollTouchPoint: NSPoint?
    private var scrollPendingDelta: CGPoint = .zero
    private var tracking: NSTrackingArea?
    private var negotiateTask: Task<Void, Never>?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true

        sampleLayer.videoGravity = .resizeAspect
        sampleLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(sampleLayer)

        metalLayer.device = metalDevice
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = false
        metalLayer.isHidden = true
        layer?.addSublayer(metalLayer)

        rippleLayer.fillColor = NSColor.clear.cgColor
        rippleLayer.strokeColor = NSColor.controlAccentColor.cgColor
        rippleLayer.lineWidth = 2.5
        rippleLayer.opacity = 0
        layer?.addSublayer(rippleLayer)

        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    deinit {
        negotiateTask?.cancel()
        screenClient?.stop()
        sharedClient?.stop()
    }

    override var acceptsFirstResponder: Bool {
        acceptsKeyboardInput
    }

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
        true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let rect = videoRect
        sampleLayer.frame = bounds
        metalLayer.frame = rect
        let scale = window?.backingScaleFactor ?? 2.0
        metalLayer.contentsScale = scale
        if rect.width > 0, rect.height > 0 {
            metalLayer.drawableSize = CGSize(width: rect.width * scale, height: rect.height * scale)
        }
        rippleLayer.frame = bounds
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking {
            removeTrackingArea(tracking)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil,
        )
        addTrackingArea(area)
        tracking = area
    }

    // MARK: - Stream Connection

    func connect(to endpoint: VPhoneWallEndpoint?, profile: VPhoneWallStreamProfile) {
        currentProfile = profile
        guard self.endpoint != endpoint else {
            updateProfile(profile)
            return
        }
        disconnect()
        self.endpoint = endpoint
        guard let endpoint else { return }

        // Negotiate Milestone 3 zero-copy UMA shared memory first; seamlessly
        // fall back to /v1/host/screen on older 3.3.x bundles.
        negotiateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if let shm = VPhoneWallSharedFrameClient(
                socketPath: endpoint.controlSocketPath,
                onFrame: { [weak self] frame in self?.renderSharedFrame(frame) },
                onMetrics: { [weak self] metrics in
                    self?.onMetrics?(metrics.fps, metrics.sourceWidth, metrics.sourceHeight, .sharedMemoryUMA)
                },
                onFallbackNeeded: { [weak self] in
                    guard let self, self.endpoint == endpoint else { return }
                    self.startHostScreenFallback(endpoint: endpoint)
                },
            ) {
                let attached = await shm.tryStart(initialProfile: self.currentProfile)
                guard !Task.isCancelled, self.endpoint == endpoint else {
                    shm.stop()
                    return
                }
                if attached {
                    self.sharedClient = shm
                    self.setBackend(.metalZeroCopy)
                    return
                }
                shm.stop()
            }
            guard !Task.isCancelled, self.endpoint == endpoint else { return }
            self.startHostScreenFallback(endpoint: endpoint)
        }
    }

    func updateProfile(_ profile: VPhoneWallStreamProfile) {
        currentProfile = profile
        screenClient?.updateProfile(profile)
        sharedClient?.updateProfile(profile)
    }

    func disconnect() {
        negotiateTask?.cancel()
        negotiateTask = nil
        screenClient?.stop()
        screenClient = nil
        sharedClient?.stop()
        sharedClient = nil
        endpoint = nil
        sampleLayer.sampleBufferRenderer.flush()
    }

    private func startHostScreenFallback(endpoint: VPhoneWallEndpoint) {
        sharedClient?.stop()
        sharedClient = nil
        setBackend(.sampleBuffer)
        let client = VPhoneWallScreenClient(
            endpoint: endpoint,
            onFrame: { [weak self] update in self?.renderSampleBuffer(update) },
            onMetrics: { [weak self] metrics in
                self?.onMetrics?(metrics.fps, metrics.sourceWidth, metrics.sourceHeight, .hostScreenHEVC)
            },
        )
        screenClient = client
        client.start(initialProfile: currentProfile)
    }

    private func setBackend(_ next: RenderBackend) {
        backend = next
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sampleLayer.isHidden = (next != .sampleBuffer)
        metalLayer.isHidden = (next != .metalZeroCopy)
        CATransaction.commit()
        needsLayout = true
    }

    // MARK: - Rendering

    private func renderSampleBuffer(_ update: VPhoneWallScreenClient.FrameUpdate) {
        if update.sourceWidth > 0, update.sourceHeight > 0 {
            let next = CGSize(width: update.sourceWidth, height: update.sourceHeight)
            if next != sourceSize {
                sourceSize = next
                needsLayout = true
            }
        }
        let renderer = sampleLayer.sampleBufferRenderer
        if renderer.status == .failed {
            renderer.flush()
            screenClient?.requestKeyFrame()
        }
        renderer.enqueue(update.sampleBuffer)
    }

    private func renderSharedFrame(_ frame: VPhoneWallSharedFrameClient.SharedFrame) {
        let next = CGSize(width: frame.width, height: frame.height)
        if next != sourceSize {
            sourceSize = next
            needsLayout = true
        }
        guard let queue = metalQueue,
              let drawable = metalLayer.nextDrawable(),
              let cb = queue.makeCommandBuffer(),
              let blit = cb.makeBlitCommandEncoder()
        else { return }

        let dst = drawable.texture
        let copyW = min(frame.texture.width, dst.width)
        let copyH = min(frame.texture.height, dst.height)
        if copyW > 0, copyH > 0 {
            blit.copy(
                from: frame.texture,
                sourceSlice: 0,
                sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: copyW, height: copyH, depth: 1),
                to: dst,
                destinationSlice: 0,
                destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            )
        }
        blit.endEncoding()
        cb.present(drawable)
        cb.commit()
    }

    // MARK: - Sync Ripple Feedback

    func showSyncRipple(at normalized: VPhoneWallNormalizedPoint) {
        let rect = videoRect
        guard rect.width > 0, rect.height > 0 else { return }
        let cx = rect.minX + CGFloat(normalized.x) * rect.width
        let cy = rect.minY + CGFloat(1.0 - normalized.y) * rect.height
        let radius: CGFloat = max(10, min(20, rect.width * 0.06))
        let circle = CGPath(
            ellipseIn: CGRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2),
            transform: nil,
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rippleLayer.path = circle
        rippleLayer.opacity = 0.95
        CATransaction.commit()

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.95
        fade.toValue = 0.0
        fade.duration = 0.25
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        rippleLayer.add(fade, forKey: "rippleFade")
    }

    // MARK: - Geometry

    /// Aspect-fitted display rect inside `bounds` (AppKit bottom-left coordinates).
    var videoRect: NSRect {
        Self.aspectFitRect(sourceSize: sourceSize, in: bounds)
    }

    nonisolated static func aspectFitRect(sourceSize: CGSize, in container: NSRect) -> NSRect {
        guard container.width > 0, container.height > 0, sourceSize.width > 0, sourceSize.height > 0 else {
            return container
        }
        let scale = min(container.width / sourceSize.width, container.height / sourceSize.height)
        let w = sourceSize.width * scale
        let h = sourceSize.height * scale
        return NSRect(
            x: container.midX - w / 2,
            y: container.midY - h / 2,
            width: w,
            height: h,
        )
    }

    nonisolated static func normalizePoint(_ localPoint: NSPoint, in videoRect: NSRect) -> VPhoneWallNormalizedPoint? {
        guard videoRect.width > 0, videoRect.height > 0, videoRect.contains(localPoint) else {
            return nil
        }
        let nx = Double((localPoint.x - videoRect.minX) / videoRect.width)
        let ny = Double(1.0 - (localPoint.y - videoRect.minY) / videoRect.height)
        return VPhoneWallNormalizedPoint(x: nx, y: ny)
    }

    /// Computes iOS digitizer edge bitmask (`1` top, `2` bottom, `4` right, `8` left, `0` none)
    /// when a touch starts near the display edge — required by SpringBoard/UIKit for Lock Screen
    /// unlock, Home indicator swipe-up, Control Center, and Back edge-pan gestures.
    nonisolated static func hitTestEdge(_ localPoint: NSPoint, in rect: NSRect) -> Int {
        guard rect.width > 0, rect.height > 0 else { return 0 }
        let bottomThreshold = max(24, rect.height * 0.085)
        let topThreshold = max(22, rect.height * 0.065)
        let sideThreshold = max(16, rect.width * 0.07)

        let leftDist = localPoint.x - rect.minX
        let rightDist = rect.maxX - localPoint.x
        let bottomDist = localPoint.y - rect.minY
        let topDist = rect.maxY - localPoint.y

        let candidates: [(edge: Int, dist: CGFloat, limit: CGFloat)] = [
            (2, bottomDist, bottomThreshold),
            (1, topDist, topThreshold),
            (8, leftDist, sideThreshold),
            (4, rightDist, sideThreshold),
        ]
        var bestEdge = 0
        var bestRatio: CGFloat = 1.0
        for item in candidates where item.dist < item.limit {
            let ratio = item.dist / item.limit
            if ratio < bestRatio {
                bestRatio = ratio
                bestEdge = item.edge
            }
        }
        return bestEdge
    }

    // MARK: - Mouse & Keyboard Events

    override func mouseEntered(with _: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with _: NSEvent) {
        onHoverChanged?(false)
    }

    override func mouseDown(with event: NSEvent) {
        finishScrollTouchIfNeeded()
        if acceptsKeyboardInput {
            window?.makeFirstResponder(self)
        }
        if event.clickCount == 2, let onDoubleClick {
            onDoubleClick()
            return
        }
        guard isInteractionEnabled else { return }
        let rect = videoRect
        let local = convert(event.locationInWindow, from: nil)
        guard let normalized = Self.normalizePoint(local, in: rect) else { return }
        let edge = Self.hitTestEdge(local, in: rect)
        isDraggingTouch = true
        onTouchBegin?(normalized, edge)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isInteractionEnabled, isDraggingTouch else { return }
        let local = convert(event.locationInWindow, from: nil)
        let rect = videoRect
        guard rect.width > 0, rect.height > 0 else { return }
        let nx = Double((local.x - rect.minX) / rect.width)
        let ny = Double(1.0 - (local.y - rect.minY) / rect.height)
        onTouchMove?(VPhoneWallNormalizedPoint(x: nx, y: ny))
    }

    override func mouseUp(with event: NSEvent) {
        guard isDraggingTouch else { return }
        isDraggingTouch = false
        let local = convert(event.locationInWindow, from: nil)
        let rect = videoRect
        let nx = rect.width > 0 ? Double((local.x - rect.minX) / rect.width) : 0.5
        let ny = rect.height > 0 ? Double(1.0 - (local.y - rect.minY) / rect.height) : 0.5
        onTouchEnd?(VPhoneWallNormalizedPoint(x: nx, y: ny))
    }

    /// Replays Mac trackpad two-finger scrolling as a smooth synthetic iOS
    /// finger swipe (`input.touch`), matching native `VPhoneVirtualMachineView`:
    /// ignores momentum so iOS decelerates naturally, and snaps upward swipes
    /// starting in the bottom 15% Home strip to the bottom edge (`edge = 2`)
    /// so two-finger swipe-up unlocks the Lock Screen and goes Home.
    override func scrollWheel(with event: NSEvent) {
        guard isInteractionEnabled else {
            super.scrollWheel(with: event)
            return
        }
        let rect = videoRect
        let pointer = convert(event.locationInWindow, from: nil)
        guard rect.contains(pointer) else {
            finishScrollTouchIfNeeded()
            super.scrollWheel(with: event)
            return
        }

        // Ignore AppKit momentum so iOS applies its own natural deceleration.
        guard event.momentumPhase.isEmpty else {
            finishScrollTouchIfNeeded()
            return
        }

        // Match VPhoneVirtualMachineView+TrackpadGestures physical finger direction.
        var dx = -event.scrollingDeltaX
        var dy = event.scrollingDeltaY
        if event.isDirectionInvertedFromDevice {
            dx = -dx
            dy = -dy
        }
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1.5 : 8.0
        let delta = CGPoint(x: dx * scale, y: dy * scale)

        switch event.phase {
        case .began, .mayBegin:
            finishScrollTouchIfNeeded()
            applyScrollDelta(delta, pointer: pointer, in: rect)
        case .ended, .cancelled:
            applyScrollDelta(delta, pointer: pointer, in: rect)
            finishScrollTouchIfNeeded()
        default:
            applyScrollDelta(delta, pointer: pointer, in: rect)
            if event.phase.isEmpty {
                finishScrollTouchIfNeeded()
            }
        }
    }

    private func applyScrollDelta(_ delta: CGPoint, pointer: NSPoint, in rect: NSRect) {
        guard delta != .zero else { return }
        if scrollTouchPoint == nil {
            scrollPendingDelta.x += delta.x
            scrollPendingDelta.y += delta.y
            guard hypot(scrollPendingDelta.x, scrollPendingDelta.y) >= 3 else { return }
            let carry = scrollPendingDelta
            scrollPendingDelta = .zero

            // If swiping upward starting near the bottom Home bar strip, snap to bottom edge with edge=2.
            let bottomFraction = (pointer.y - rect.minY) / max(1, rect.height)
            let startPoint: NSPoint
            let edge: Int
            if carry.y > abs(carry.x), bottomFraction <= 0.16 {
                startPoint = NSPoint(x: pointer.x, y: rect.minY + 1)
                edge = 2
            } else {
                startPoint = pointer
                edge = Self.hitTestEdge(pointer, in: rect)
            }
            scrollTouchPoint = startPoint
            let normStart = VPhoneWallNormalizedPoint(
                x: Double((startPoint.x - rect.minX) / rect.width),
                y: Double(1.0 - (startPoint.y - rect.minY) / rect.height),
            )
            onTouchBegin?(normStart, edge)
            advanceScrollTouch(by: carry, in: rect)
            return
        }
        advanceScrollTouch(by: delta, in: rect)
    }

    private func advanceScrollTouch(by delta: CGPoint, in rect: NSRect) {
        guard let current = scrollTouchPoint else { return }
        let next = NSPoint(
            x: min(max(current.x + delta.x, rect.minX), rect.maxX),
            y: min(max(current.y + delta.y, rect.minY), rect.maxY),
        )
        scrollTouchPoint = next
        let norm = VPhoneWallNormalizedPoint(
            x: Double((next.x - rect.minX) / rect.width),
            y: Double(1.0 - (next.y - rect.minY) / rect.height),
        )
        onTouchMove?(norm)
    }

    private func finishScrollTouchIfNeeded() {
        scrollPendingDelta = .zero
        guard let current = scrollTouchPoint else { return }
        scrollTouchPoint = nil
        let rect = videoRect
        let norm = VPhoneWallNormalizedPoint(
            x: rect.width > 0 ? Double((current.x - rect.minX) / rect.width) : 0.5,
            y: rect.height > 0 ? Double(1.0 - (current.y - rect.minY) / rect.height) : 0.5,
        )
        onTouchEnd?(norm)
    }

    override func keyDown(with event: NSEvent) {
        guard acceptsKeyboardInput, isInteractionEnabled else {
            super.keyDown(with: event)
            return
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "v" {
            if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
                onPasteText?(text)
            }
            return
        }
        onKeyEvent?(event)
    }

    // MARK: - IPA Drag & Drop

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        ipaURL(from: sender) != nil ? .copy : []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let url = ipaURL(from: sender) else { return false }
        onDropIPA?(url)
        return true
    }

    private func ipaURL(from info: any NSDraggingInfo) -> URL? {
        let urls = info.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true],
        ) as? [URL] ?? []
        return urls.first { $0.pathExtension.lowercased() == "ipa" }
    }
}
