import AVFoundation
import CoreMedia
import Foundation
import VPhoneCoreKit

// MARK: - Host Screen WebSocket Client

/// Pulls encoded video frames from `ws://127.0.0.1:<port>/v1/host/screen`
/// using `VPhoneHostScreenProtocol` and turns them into ready-to-display
/// `CMSampleBuffer` instances for `AVSampleBufferDisplayLayer`.
final nonisolated class VPhoneWallScreenClient: @unchecked Sendable {
    struct FrameUpdate: @unchecked Sendable {
        let sampleBuffer: CMSampleBuffer
        let sourceWidth: Int
        let sourceHeight: Int
        let encodedWidth: Int
        let encodedHeight: Int
    }

    struct Metrics: Sendable {
        let fps: Double
        let sourceWidth: Int
        let sourceHeight: Int
    }

    private let endpoint: VPhoneWallEndpoint
    private let lock = NSLock()
    private var profile: VPhoneWallStreamProfile = .suspended
    private var forceKeyFrame = true
    private var stopped = false
    private var loopTask: Task<Void, Never>?
    private var activeTask: URLSessionWebSocketTask?
    private var session: URLSession

    private var formatDescription: CMVideoFormatDescription?
    private var currentSessionID: Int = -1
    private var currentCodec: VPhoneHostScreenProtocol.Codec = .hevc
    private var nextRequestID: UInt64 = 1

    private var onFrame: @MainActor @Sendable (FrameUpdate) -> Void
    private var onMetrics: @MainActor @Sendable (Metrics) -> Void
    private var onDisconnected: @MainActor @Sendable (String?) -> Void

    init(
        endpoint: VPhoneWallEndpoint,
        onFrame: @escaping @MainActor @Sendable (FrameUpdate) -> Void,
        onMetrics: @escaping @MainActor @Sendable (Metrics) -> Void,
        onDisconnected: @escaping @MainActor @Sendable (String?) -> Void = { _ in },
    ) {
        self.endpoint = endpoint
        self.onFrame = onFrame
        self.onMetrics = onMetrics
        self.onDisconnected = onDisconnected
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 15
        session = URLSession(configuration: configuration)
    }

    deinit {
        stop()
    }

    func start(initialProfile: VPhoneWallStreamProfile) {
        lock.withLock {
            stopped = false
            profile = initialProfile
            forceKeyFrame = true
        }
        guard lock.withLock({ loopTask == nil }) else { return }
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            await self?.runLoop()
            return ()
        }
        lock.withLock { loopTask = task }
    }

    func updateProfile(_ next: VPhoneWallStreamProfile) {
        lock.withLock {
            let wasSuspended = profile.isSuspended
            profile = next
            if wasSuspended, !next.isSuspended {
                forceKeyFrame = true
            }
        }
    }

    func requestKeyFrame() {
        lock.withLock { forceKeyFrame = true }
    }

    func stop() {
        let (task, ws) = lock.withLock { () -> (Task<Void, Never>?, URLSessionWebSocketTask?) in
            stopped = true
            let t = loopTask
            let w = activeTask
            loopTask = nil
            activeTask = nil
            return (t, w)
        }
        ws?.cancel(with: .normalClosure, reason: nil)
        task?.cancel()
        session.invalidateAndCancel()
    }

    // MARK: - Pull Loop

    private func runLoop() async {
        var backoffMs: UInt64 = 300
        while !Task.isCancelled && !isStopped() {
            let current = currentProfile()
            if current.isSuspended {
                closeSocket()
                await MainActor.run { [onMetrics] in
                    onMetrics(Metrics(fps: 0, sourceWidth: 0, sourceHeight: 0))
                }
                try? await Task.sleep(for: .milliseconds(120))
                continue
            }

            guard let url = screenWebSocketURL() else {
                await MainActor.run { [onDisconnected] in onDisconnected("Invalid screen stream URL") }
                return
            }

            let ws = session.webSocketTask(with: url)
            ws.maximumMessageSize = 16 * 1024 * 1024
            lock.withLock {
                activeTask = ws
                forceKeyFrame = true
                formatDescription = nil
                currentSessionID = -1
            }
            ws.resume()

            var frameTimestamps: [UInt64] = []
            var lastMetricsAt = DispatchTime.now().uptimeNanoseconds
            var lastSourceW = 0
            var lastSourceH = 0
            var connectedOnce = false

            do {
                while !Task.isCancelled && !isStopped() {
                    let prof = currentProfile()
                    if prof.isSuspended {
                        closeSocket()
                        break
                    }

                    let startedAt = DispatchTime.now().uptimeNanoseconds
                    let needKey = consumeForceKeyFrame()
                    let reqID = nextID()
                    let payload = Self.encodeRequest(
                        id: reqID,
                        codec: .hevc,
                        profile: prof,
                        key: needKey,
                    )
                    try await ws.send(.string(payload))
                    let message = try await ws.receive()
                    connectedOnce = true
                    backoffMs = 300

                    let binary: Data
                    switch message {
                    case let .data(data):
                        binary = data
                    case let .string(text):
                        binary = Data(text.utf8)
                    @unknown default:
                        continue
                    }

                    if let parsed = Self.parseBinaryFrame(binary) {
                        if let err = parsed.errorMessage {
                            if parsed.errorCode == "codec_unavailable" {
                                lock.withLock { currentCodec = .h264 }
                            }
                            throw NSError(domain: "VPhoneWallScreenClient", code: 1, userInfo: [NSLocalizedDescriptionKey: err])
                        }
                        if parsed.sourceWidth > 0, parsed.sourceHeight > 0 {
                            lastSourceW = parsed.sourceWidth
                            lastSourceH = parsed.sourceHeight
                        }
                        if parsed.status == "frame", !parsed.payload.isEmpty {
                            if let sample = makeSampleBuffer(from: parsed) {
                                let update = FrameUpdate(
                                    sampleBuffer: sample,
                                    sourceWidth: parsed.sourceWidth,
                                    sourceHeight: parsed.sourceHeight,
                                    encodedWidth: parsed.width,
                                    encodedHeight: parsed.height,
                                )
                                await MainActor.run { [onFrame] in onFrame(update) }
                                let now = DispatchTime.now().uptimeNanoseconds
                                frameTimestamps.append(now)
                            }
                        }
                    }

                    let now = DispatchTime.now().uptimeNanoseconds
                    frameTimestamps.removeAll { now - $0 > 1_000_000_000 }
                    if now - lastMetricsAt >= 500_000_000 {
                        lastMetricsAt = now
                        let measuredFPS = Double(frameTimestamps.count)
                        let sw = lastSourceW
                        let sh = lastSourceH
                        await MainActor.run { [onMetrics] in
                            onMetrics(Metrics(fps: measuredFPS, sourceWidth: sw, sourceHeight: sh))
                        }
                    }

                    let targetIntervalNs = UInt64(1_000_000_000 / max(1, prof.fps))
                    let elapsedNs = now >= startedAt ? (now - startedAt) : 0
                    if elapsedNs < targetIntervalNs {
                        try? await Task.sleep(nanoseconds: targetIntervalNs - elapsedNs)
                    }
                }
            } catch {
                closeSocket()
                if !isStopped() && !Task.isCancelled {
                    if connectedOnce {
                        await MainActor.run { [onDisconnected] in
                            onDisconnected(error.localizedDescription)
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(backoffMs))
                    backoffMs = min(3000, backoffMs * 2)
                }
            }
        }
        closeSocket()
    }

    private func isStopped() -> Bool {
        lock.withLock { stopped }
    }

    private func currentProfile() -> VPhoneWallStreamProfile {
        lock.withLock { profile }
    }

    private func consumeForceKeyFrame() -> Bool {
        lock.withLock {
            let v = forceKeyFrame
            forceKeyFrame = false
            return v
        }
    }

    private func nextID() -> UInt64 {
        lock.withLock {
            defer { nextRequestID &+= 1 }
            return nextRequestID
        }
    }

    private func closeSocket() {
        let ws = lock.withLock { () -> URLSessionWebSocketTask? in
            let w = activeTask
            activeTask = nil
            return w
        }
        ws?.cancel(with: .normalClosure, reason: nil)
    }

    private func screenWebSocketURL() -> URL? {
        guard var components = URLComponents(url: endpoint.baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.scheme = components.scheme == "https" ? "wss" : "ws"
        components.path = VPhoneHostScreenProtocol.path
        components.queryItems = [URLQueryItem(name: "token", value: endpoint.token)]
        return components.url
    }

    // MARK: - Wire Encoding & Decoding

    struct ParsedFrame: Sendable {
        let id: UInt64
        let status: String
        let session: Int
        let codec: VPhoneHostScreenProtocol.Codec
        let key: Bool
        let width: Int
        let height: Int
        let sourceWidth: Int
        let sourceHeight: Int
        let record: Data?
        let payload: Data
        let errorCode: String?
        let errorMessage: String?
    }

    static func encodeRequest(
        id: UInt64,
        codec: VPhoneHostScreenProtocol.Codec,
        profile: VPhoneWallStreamProfile,
        key: Bool,
    ) -> String {
        """
        {"id":\(id),"codec":"\(codec.rawValue)","box":[\(profile.boxWidth),\(profile.boxHeight)],"fps":\(profile.fps),"bitrate":\(profile.bitrate),"key":\(key ? "true" : "false")}
        """
    }

    static func parseBinaryFrame(_ data: Data) -> ParsedFrame? {
        guard data.count >= 4 else { return nil }
        let headerLength = data.withUnsafeBytes { ptr -> Int in
            Int(UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 0, as: UInt32.self)))
        }
        guard headerLength > 0, 4 + headerLength <= data.count else { return nil }
        let headerData = data.subdata(in: 4 ..< (4 + headerLength))
        guard let json = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any] else {
            return nil
        }
        let id = (json["id"] as? NSNumber)?.uint64Value ?? 0
        if let err = json["error"] as? [String: Any] {
            return ParsedFrame(
                id: id,
                status: "error",
                session: 0,
                codec: .hevc,
                key: false,
                width: 0,
                height: 0,
                sourceWidth: 0,
                sourceHeight: 0,
                record: nil,
                payload: Data(),
                errorCode: err["code"] as? String,
                errorMessage: err["message"] as? String ?? "screen stream error",
            )
        }
        let status = json["status"] as? String ?? ""
        let sessionID = (json["session"] as? NSNumber)?.intValue ?? 0
        let codecName = json["codec"] as? String ?? "hevc"
        let codec = VPhoneHostScreenProtocol.Codec(rawValue: codecName) ?? .hevc
        let key = json["key"] as? Bool ?? false
        let width = (json["width"] as? NSNumber)?.intValue ?? 0
        let height = (json["height"] as? NSNumber)?.intValue ?? 0
        let sourceWidth = (json["sourceWidth"] as? NSNumber)?.intValue ?? width
        let sourceHeight = (json["sourceHeight"] as? NSNumber)?.intValue ?? height
        let record = (json["record"] as? String).flatMap { Data(base64Encoded: $0) }
        let payload = data.subdata(in: (4 + headerLength) ..< data.count)
        return ParsedFrame(
            id: id,
            status: status,
            session: sessionID,
            codec: codec,
            key: key,
            width: width,
            height: height,
            sourceWidth: sourceWidth,
            sourceHeight: sourceHeight,
            record: record,
            payload: payload,
            errorCode: nil,
            errorMessage: nil,
        )
    }

    // MARK: - CMSampleBuffer Construction

    private func makeSampleBuffer(from frame: ParsedFrame) -> CMSampleBuffer? {
        let fmt: CMVideoFormatDescription? = lock.withLock {
            if let record = frame.record, !record.isEmpty,
               formatDescription == nil || currentSessionID != frame.session || currentCodec != frame.codec
            {
                if let built = Self.makeFormatDescription(
                    codec: frame.codec,
                    width: Int32(frame.width),
                    height: Int32(frame.height),
                    record: record,
                ) {
                    formatDescription = built
                    currentSessionID = frame.session
                    currentCodec = frame.codec
                }
            }
            return formatDescription
        }
        guard let fmt else {
            requestKeyFrame()
            return nil
        }

        let length = frame.payload.count
        var blockBuffer: CMBlockBuffer?
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: length,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: length,
            flags: 0,
            blockBufferOut: &blockBuffer,
        )
        guard allocStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }
        let copyStatus = frame.payload.withUnsafeBytes { bytes -> OSStatus in
            guard let base = bytes.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: length,
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var sampleSize = length
        let nowSec = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000.0
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(seconds: nowSec, preferredTimescale: 90000),
            decodeTimeStamp: .invalid,
        )
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: fmt,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer,
        )
        guard sampleStatus == noErr, let sampleBuffer else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first
        {
            first[kCMSampleAttachmentKey_DisplayImmediately] = kCFBooleanTrue
            if !frame.key {
                first[kCMSampleAttachmentKey_NotSync] = kCFBooleanTrue
            }
        }
        return sampleBuffer
    }

    static func makeFormatDescription(
        codec: VPhoneHostScreenProtocol.Codec,
        width: Int32,
        height: Int32,
        record: Data,
    ) -> CMVideoFormatDescription? {
        guard width > 0, height > 0 else { return nil }
        let codecType: CMVideoCodecType = codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        let atomKey = codec == .hevc ? "hvcC" : "avcC"
        let atoms: [String: Any] = [atomKey: record as NSData]
        let extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: atoms,
            kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_P3_D65,
            kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_709_2,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
        ]
        var desc: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: codecType,
            width: width,
            height: height,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &desc,
        )
        return status == noErr ? desc : nil
    }
}
