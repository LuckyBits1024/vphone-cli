public enum LayoutWitness {
    nonisolated(unsafe) public static var layout: [String: Any] = [:]
    nonisolated(unsafe) public static var reads = 0
    nonisolated(unsafe) public static var edgeEvents = 0
    nonisolated(unsafe) public static var semanticReads = 0
    nonisolated(unsafe) public static var application: String?
    nonisolated(unsafe) public static var onSemanticRead: (() -> Void)?
}
public func vp_display_layout() -> [String: Any] { LayoutWitness.reads += 1; return LayoutWitness.layout }
public func vp_display_layout_for_application(_ bundle: String) -> [String: Any] {
    LayoutWitness.application = bundle
    LayoutWitness.semanticReads += 1
    LayoutWitness.onSemanticRead?()
    return LayoutWitness.layout
}
/// The icli accessibility wrappers: each answers the JSON text a test sets (nil for a NULL result)
/// and records the arguments it was called with.
public enum IcliAXWitness {
    nonisolated(unsafe) public static var elementsJSON: String?
    nonisolated(unsafe) public static var elementAtJSON: String?
    nonisolated(unsafe) public static var elementCalls: [(pid: Int32, max: Int32)] = []
    nonisolated(unsafe) public static var pointCalls: [(pid: Int32, x: Double, y: Double)] = []
}
public func vp_icli_ax_elements(_ pid: Int32, _ maxElements: Int32) -> String? {
    IcliAXWitness.elementCalls.append((pid, maxElements))
    return IcliAXWitness.elementsJSON
}
public func vp_icli_ax_element_at(_ pid: Int32, _ x: Double, _ y: Double) -> String? {
    IcliAXWitness.pointCalls.append((pid, x, y))
    return IcliAXWitness.elementAtJSON
}
public func vp_hid_touch_edge(_ phase: Int32, _ x: Double, _ y: Double, _ edge: Int32) { LayoutWitness.edgeEvents += 1 }

public struct VPTouchSample {
    public var phase: Int32
    public var x: Double
    public var y: Double
    public var offset_ms: Double
    public var major_radius: Double
    public var minor_radius: Double
    public var pressure: Double
    public var quality: Double
    public var density: Double
    public var irregularity: Double
    public var twist: Double
    public var edge: Int32
    public var has_imu: Bool
    public var roll_delta: Double
    public var pitch_delta: Double
    public var yaw_delta: Double
    public var gyro_x: Double
    public var gyro_y: Double
    public var gyro_z: Double
    public var accel_x: Double
    public var accel_y: Double
    public var accel_z: Double

    public init(
        phase: Int32, x: Double, y: Double, offset_ms: Double,
        major_radius: Double, minor_radius: Double, pressure: Double, quality: Double,
        density: Double, irregularity: Double, twist: Double, edge: Int32, has_imu: Bool,
        roll_delta: Double, pitch_delta: Double, yaw_delta: Double,
        gyro_x: Double, gyro_y: Double, gyro_z: Double,
        accel_x: Double, accel_y: Double, accel_z: Double
    ) {
        self.phase = phase; self.x = x; self.y = y; self.offset_ms = offset_ms
        self.major_radius = major_radius; self.minor_radius = minor_radius
        self.pressure = pressure; self.quality = quality
        self.density = density; self.irregularity = irregularity; self.twist = twist
        self.edge = edge; self.has_imu = has_imu
        self.roll_delta = roll_delta; self.pitch_delta = pitch_delta; self.yaw_delta = yaw_delta
        self.gyro_x = gyro_x; self.gyro_y = gyro_y; self.gyro_z = gyro_z
        self.accel_x = accel_x; self.accel_y = accel_y; self.accel_z = accel_z
    }
}

public enum NativeTouchWitness {
    nonisolated(unsafe) public static var playedBatches: [[VPTouchSample]] = []
    nonisolated(unsafe) public static var lastCoupledIMU = false
    nonisolated(unsafe) public static var idleIMUEnabled = false
    nonisolated(unsafe) public static var idleBasePose: (roll: Double, pitch: Double, yaw: Double) = (0, 52, 0)
}

public func vp_hid_play_touch_samples(_ samples: UnsafePointer<VPTouchSample>?, _ count: Int, _ coupleIMU: Bool) -> Bool {
    guard let samples, count > 0 else { return false }
    NativeTouchWitness.playedBatches.append(Array(UnsafeBufferPointer(start: samples, count: count)))
    NativeTouchWitness.lastCoupledIMU = coupleIMU
    return true
}

public func vp_hid_set_idle_imu(_ enabled: Bool, _ baseRoll: Double, _ basePitch: Double, _ baseYaw: Double) {
    NativeTouchWitness.idleIMUEnabled = enabled
    NativeTouchWitness.idleBasePose = (baseRoll, basePitch, baseYaw)
}

public func vp_hid_is_idle_imu_enabled() -> Bool {
    NativeTouchWitness.idleIMUEnabled
}
