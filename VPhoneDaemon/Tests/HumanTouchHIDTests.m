#import <Foundation/Foundation.h>
#include <assert.h>
#include <math.h>
#include <string.h>
#include <unistd.h>

#include "../Native/vphoned_touch.m"
#include "../Native/vphoned_touchscreen.m"

// MARK: - Captured IOKit & Motion Test Harness

typedef struct {
    uint32_t index;
    uint32_t identity;
    uint32_t mask;
    double x, y, pressure, twist;
    double minorRadius, majorRadius, quality, density, irregularity;
    boolean_t range, touch;
    bool usedQualityAPI;
} CapturedFinger;

static CapturedFinger gFingers[64];
static size_t gFingerCount = 0;
static uint64_t gDispatchedSenders[64];
static size_t gDispatchCount = 0;
static uint64_t gWaitDeadlines[64];
static size_t gWaitCount = 0;
static uint64_t gMockTouchRegistryID = 0x10000042aULL;

static int gGyroCaptures = 0, gGyroPublishes = 0, gGyroRestores = 0;
static int gAttCaptures = 0, gAttPublishes = 0, gAttRestores = 0;
static double gLastPitchDelta = 0, gLastGyroX = 0, gLastAccelZ = 0;

static void reset_capture(void) {
    memset(gFingers, 0, sizeof(gFingers));
    gFingerCount = 0;
    memset(gDispatchedSenders, 0, sizeof(gDispatchedSenders));
    gDispatchCount = 0;
    memset(gWaitDeadlines, 0, sizeof(gWaitDeadlines));
    gWaitCount = 0;
    gTouchSenderID = 0;
    gGyroCaptures = gGyroPublishes = gGyroRestores = 0;
    gAttCaptures = gAttPublishes = gAttRestores = 0;
    gLastPitchDelta = gLastGyroX = gLastAccelZ = 0;
}

static kern_return_t mock_wait_until(uint64_t deadline) {
    if (gWaitCount < 64) gWaitDeadlines[gWaitCount++] = deadline;
    return KERN_SUCCESS;
}

static CFArrayRef mock_copy_services(IOHIDEventSystemClientRef client) {
    (void)client;
    NSDictionary *kbd = @{@"PrimaryUsagePage": @1, @"PrimaryUsage": @6, @"RegistryID": @0x100000100ULL};
    NSDictionary *touch = @{
        @"PrimaryUsagePage": @13, @"PrimaryUsage": @4,
        @"DisplayIntegrated": @YES, @"RegistryID": @(gMockTouchRegistryID),
    };
    return CFBridgingRetain(@[kbd, touch]);
}

static CFTypeRef mock_copy_property(const void *service, CFStringRef key) {
    NSDictionary *dict = (__bridge NSDictionary *)service;
    id value = dict[(__bridge NSString *)key];
    return value ? CFBridgingRetain(value) : NULL;
}

static CFTypeRef mock_get_registry_id(const void *service) {
    NSDictionary *dict = (__bridge NSDictionary *)service;
    return (__bridge CFTypeRef)dict[@"RegistryID"];
}

static IOHIDEventRef mock_digitizer(CFAllocatorRef allocator, uint64_t ts, uint32_t type,
                                    uint32_t index, uint32_t identity, uint32_t mask,
                                    uint32_t buttonMask, IOHIDFloat x, IOHIDFloat y, IOHIDFloat z,
                                    IOHIDFloat pressure, IOHIDFloat twist,
                                    boolean_t range, boolean_t touch, uint32_t options) {
    (void)allocator; (void)ts; (void)type; (void)index; (void)identity; (void)mask;
    (void)buttonMask; (void)x; (void)y; (void)z; (void)pressure; (void)twist;
    (void)range; (void)touch; (void)options;
    return (void *)CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
}

static IOHIDEventRef mock_finger(CFAllocatorRef allocator, uint64_t ts, uint32_t index, uint32_t identity,
                                 uint32_t mask, IOHIDFloat x, IOHIDFloat y, IOHIDFloat z,
                                 IOHIDFloat pressure, IOHIDFloat twist,
                                 boolean_t range, boolean_t touch, uint32_t options) {
    (void)allocator; (void)ts; (void)z; (void)options;
    if (gFingerCount < 64) {
        gFingers[gFingerCount++] = (CapturedFinger){
            .index = index, .identity = identity, .mask = mask,
            .x = x, .y = y, .pressure = pressure, .twist = twist,
            .range = range, .touch = touch, .usedQualityAPI = false,
        };
    }
    return (void *)CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
}

static IOHIDEventRef mock_finger_quality(CFAllocatorRef allocator, uint64_t ts, uint32_t index, uint32_t identity,
                                         uint32_t mask, IOHIDFloat x, IOHIDFloat y, IOHIDFloat z,
                                         IOHIDFloat pressure, IOHIDFloat twist,
                                         IOHIDFloat minorRadius, IOHIDFloat majorRadius,
                                         IOHIDFloat quality, IOHIDFloat density, IOHIDFloat irregularity,
                                         boolean_t range, boolean_t touch, uint32_t options) {
    (void)allocator; (void)ts; (void)z; (void)options;
    if (gFingerCount < 64) {
        gFingers[gFingerCount++] = (CapturedFinger){
            .index = index, .identity = identity, .mask = mask,
            .x = x, .y = y, .pressure = pressure, .twist = twist,
            .minorRadius = minorRadius, .majorRadius = majorRadius,
            .quality = quality, .density = density, .irregularity = irregularity,
            .range = range, .touch = touch, .usedQualityAPI = true,
        };
    }
    return (void *)CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
}

static void mock_append(IOHIDEventRef parent, IOHIDEventRef child, uint32_t options) {
    (void)options;
    assert(parent && child);
}

static void mock_set_int(IOHIDEventRef event, uint32_t field, int value) {
    assert(event && field == VP_FIELD_IS_DISPLAY_INTEGRATED && value == 1);
}

static void mock_set_sender(IOHIDEventRef event, uint64_t sender) {
    assert(event);
    NSMutableDictionary *dict = (__bridge NSMutableDictionary *)event;
    dict[@"sender"] = @(sender);
}

static void mock_dispatch(IOHIDEventSystemClientRef client, IOHIDEventRef event) {
    assert(client == gTouchClient && event);
    NSDictionary *dict = (__bridge NSDictionary *)event;
    if (gDispatchCount < 64) {
        gDispatchedSenders[gDispatchCount++] = [dict[@"sender"] unsignedLongLongValue];
    }
}

static void mock_gyro_capture(VPMotionBaseline *b) {
    gGyroCaptures++;
    b->gyro_enabled = false;
}
static void mock_gyro_publish(const VPMotionBaseline *b, double dr, double dp, double dy,
                              double gx, double gy, double gz, double ax, double ay, double az) {
    (void)b; (void)dr; (void)dp; (void)dy; (void)gy; (void)gz; (void)ax; (void)ay; (void)az;
    gGyroPublishes++;
    gLastGyroX = gx;
}
static void mock_gyro_restore(const VPMotionBaseline *b) { (void)b; gGyroRestores++; }

static void mock_att_capture(VPMotionBaseline *b) {
    gAttCaptures++;
    b->attitude_enabled = true;
    b->pitch = 45.0;
}
static void mock_att_publish(const VPMotionBaseline *b, double dr, double dp, double dy,
                             double gx, double gy, double gz, double ax, double ay, double az) {
    (void)dr; (void)dy; (void)gx; (void)gy; (void)gz; (void)ax; (void)ay;
    assert(b->attitude_enabled && fabs(b->pitch - 45.0) < 1e-9);
    gAttPublishes++;
    gLastPitchDelta = dp;
    gLastAccelZ = az;
}
static void mock_att_restore(const VPMotionBaseline *b) { (void)b; gAttRestores++; }

static void test_touchscreen_metadata(void) {
    NSDictionary<NSString *, id> *props = vp_touchscreen_properties(nil);
    assert([props[@"VendorID"] unsignedIntValue] == 0x05ac);
    assert([props[@"ProductID"] unsignedIntValue] != 0x7651);
    assert([props[@"Transport"] isEqualToString:@"SPI"]);
    assert([props[@"Built-In"] boolValue] == YES);
    assert([props[@"DisplayIntegrated"] boolValue] == YES);
    assert([props[@"PrimaryUsagePage"] unsignedIntValue] == 13);
    assert([props[@"PrimaryUsage"] unsignedIntValue] == 4);

    NSString *pidStr = [NSString stringWithFormat:@"%d", getpid()];
    NSString *serial = props[@"SerialNumber"];
    assert([serial isKindOfClass:NSString.class] && serial.length >= 10);
    assert(![serial isEqualToString:pidStr]);
    // Deterministic across invocations.
    assert([serial isEqualToString:vp_touchscreen_properties(nil)[@"SerialNumber"]]);

    // No "vphone" string leaked anywhere in HID properties.
    for (id key in props) {
        id val = props[key];
        if ([val isKindOfClass:NSString.class]) {
            assert([(NSString *)val rangeOfString:@"vphone" options:NSCaseInsensitiveSearch].location == NSNotFound);
        }
    }
}

static void test_rich_playback_and_imu_hooks(void) {
    reset_capture();
    gTouchClient = (void *)1;
    gTouchQueue = dispatch_queue_create("human-touch-hid-tests", DISPATCH_QUEUE_SERIAL);
    pDigitizer = mock_digitizer;
    pFinger = mock_finger;
    pFingerQuality = mock_finger_quality;
    pAppend = mock_append;
    pSetInt = mock_set_int;
    pSetSender = mock_set_sender;
    pDispatch = mock_dispatch;
    pCopyServices = mock_copy_services;
    pCopyProperty = mock_copy_property;
    pGetRegistryID = mock_get_registry_id;
    pWaitUntil = mock_wait_until;
    vp_hid_register_gyro_hooks(mock_gyro_capture, mock_gyro_publish, mock_gyro_restore);
    vp_hid_register_attitude_hooks(mock_att_capture, mock_att_publish, mock_att_restore);

    VPTouchSample samples[4] = {
        { .phase = 0, .x = 0.01, .y = 0.50, .offset_ms = 0.0,
          .major_radius = 4.2, .minor_radius = 3.6, .pressure = 0.25,
          .quality = 0.80, .density = 0.82, .irregularity = 0.11, .twist = -8.0, .edge = 8,
          .has_imu = true, .pitch_delta = -0.4, .gyro_x = -0.35, .accel_z = -0.03 },
        { .phase = 1, .x = 0.35, .y = 0.49, .offset_ms = 16.7,
          .major_radius = 5.4, .minor_radius = 4.6, .pressure = 0.32,
          .quality = 0.94, .density = 0.88, .irregularity = 0.09, .twist = -7.0, .edge = 8,
          .has_imu = true, .pitch_delta = 0.2, .gyro_x = 0.62, .accel_z = -0.01 },
        { .phase = 3, .x = 0.60, .y = 0.48, .offset_ms = 33.4,
          .major_radius = 0.0, .minor_radius = 0.0, .pressure = 0.0,
          .quality = 0.72, .density = 0.0, .irregularity = 0.0, .twist = -6.0, .edge = 8,
          .has_imu = true, .pitch_delta = 0.3, .gyro_x = 0.10, .accel_z = 0.01 },
        // IMU-only damped recovery frame (phase == -1): must NOT dispatch a touch event.
        { .phase = -1, .x = 0.60, .y = 0.48, .offset_ms = 50.1,
          .has_imu = true, .pitch_delta = 0.0, .gyro_x = 0.0, .accel_z = 0.0 },
    };

    assert(vp_hid_play_touch_samples(samples, 4, true));
    assert(gDispatchCount == 3);
    assert(gFingerCount == 3);
    // Dynamic touchscreen sender ID resolved from IOHIDServiceClientGetRegistryID, not open-source constant.
    for (size_t i = 0; i < 3; i++) {
        assert(gDispatchedSenders[i] == gMockTouchRegistryID);
        assert(gDispatchedSenders[i] != kFallbackSenderID);
    }
    // Rich quality API used with exact radius, pressure, and edge flags.
    assert(gFingers[0].usedQualityAPI && gFingers[0].range == 1 && gFingers[0].touch == 1);
    assert(fabs(gFingers[0].majorRadius - 4.2) < 1e-6 && fabs(gFingers[0].minorRadius - 3.6) < 1e-6);
    assert((gFingers[0].mask & VP_DIG_FROM_EDGE) != 0);
    assert(((gFingers[0].mask >> VP_DIG_AIM_SHIFT) & 0xF) == 8);
    assert(gFingers[1].usedQualityAPI && fabs(gFingers[1].majorRadius - 5.4) < 1e-6);
    assert(gFingers[2].range == 0 && gFingers[2].touch == 0 && fabs(gFingers[2].pressure) < 1e-6);

    // Monotonic wait deadlines for offset_ms > 0 frames.
    assert(gWaitCount == 3);
    assert(gWaitDeadlines[0] < gWaitDeadlines[1] && gWaitDeadlines[1] < gWaitDeadlines[2]);

    // Coupled IMU lifecycle: capture once, publish all 4 frames (including phase -1), restore once.
    assert(gGyroCaptures == 1 && gGyroPublishes == 4 && gGyroRestores == 1);
    assert(gAttCaptures == 1 && gAttPublishes == 4 && gAttRestores == 1);
    assert(fabs(gLastPitchDelta) < 1e-9 && fabs(gLastGyroX) < 1e-9 && fabs(gLastAccelZ) < 1e-9);

    // Fallback when IOHIDEventCreateDigitizerFingerEventWithQuality is absent.
    reset_capture();
    pFingerQuality = NULL;
    assert(vp_hid_play_touch_samples(samples, 3, false));
    assert(gDispatchCount == 3 && gFingerCount == 3);
    assert(!gFingers[0].usedQualityAPI);
    assert(gGyroCaptures == 0 && gAttCaptures == 0);
}

static bool gMockAttitudePersistedEnabled = false;
static double gCapturedBasePitch = 0.0;
static double gIdleGyroSamples[32];
static size_t gIdleGyroCount = 0;

static void mock_att_capture_unpersisted(VPMotionBaseline *b) {
    gAttCaptures++;
    b->attitude_enabled = gMockAttitudePersistedEnabled;
    b->roll = 0.0;
    b->pitch = 0.0;
    b->yaw = 0.0;
}

static void mock_att_publish_record_base(const VPMotionBaseline *b, double dr, double dp, double dy,
                                         double gx, double gy, double gz, double ax, double ay, double az) {
    (void)dr; (void)dp; (void)dy; (void)gy; (void)gz; (void)ax; (void)ay; (void)az;
    assert(b->attitude_enabled);
    gAttPublishes++;
    gCapturedBasePitch = b->pitch;
    if (gIdleGyroCount < 32) gIdleGyroSamples[gIdleGyroCount++] = gx;
}

static void test_idle_imu_and_seamless_handoff(void) {
    reset_capture();
    gMockAttitudePersistedEnabled = false;
    gCapturedBasePitch = 0.0;
    gIdleGyroCount = 0;
    gTouchClient = (void *)1;
    pFingerQuality = mock_finger_quality;
    vp_hid_register_gyro_hooks(mock_gyro_capture, mock_gyro_publish, mock_gyro_restore);
    vp_hid_register_attitude_hooks(mock_att_capture_unpersisted, mock_att_publish_record_base, mock_att_restore);

    // Enable continuous idle handheld IMU around pitch = 54 deg.
    vp_hid_set_idle_imu(true, 1.5, 54.0, -2.0);
    assert(vp_hid_is_idle_imu_enabled());
    assert(gAttPublishes >= 1 && gGyroPublishes >= 1);
    assert(fabs(gCapturedBasePitch - 54.0) < 1e-6);

    // Let 30Hz idle timer fire a couple of times and verify non-constant variance.
    usleep(95000);
    assert(gAttPublishes >= 3);
    bool varied = false;
    for (size_t i = 1; i < gIdleGyroCount; i++) {
        if (fabs(gIdleGyroSamples[i] - gIdleGyroSamples[0]) > 1e-6) { varied = true; break; }
    }
    assert(varied);

    // Play a coupled gesture while idle_imu is active: must NOT call restore (no CoreMotion stream teardown).
    int restoresBefore = gAttRestores + gGyroRestores;
    VPTouchSample tapSamples[2] = {
        { .phase = 0, .x = 0.5, .y = 0.5, .offset_ms = 0.0,
          .major_radius = 5.0, .minor_radius = 4.3, .pressure = 0.28,
          .has_imu = true, .pitch_delta = -0.35, .gyro_x = -0.25, .accel_z = -0.04 },
        { .phase = 3, .x = 0.502, .y = 0.501, .offset_ms = 20.0,
          .has_imu = true, .pitch_delta = 0.0, .gyro_x = 0.0, .accel_z = 0.0 },
    };
    assert(vp_hid_play_touch_samples(tapSamples, 2, true));
    assert(gAttRestores + gGyroRestores == restoresBefore);

    // IMU-only typing impulse (phase == -1): emits IMU without dispatching any HID touch event.
    size_t touchesBefore = gDispatchCount;
    int attBefore = gAttPublishes;
    VPTouchSample typeImpulse = {
        .phase = -1, .x = 0.5, .y = 0.75, .offset_ms = 0.0,
        .has_imu = true, .roll_delta = -0.18, .pitch_delta = -0.20, .accel_z = -0.025,
    };
    assert(vp_hid_play_touch_samples(&typeImpulse, 1, true));
    assert(gDispatchCount == touchesBefore);
    assert(gAttPublishes > attBefore);
    assert(gAttRestores + gGyroRestores == restoresBefore);

    // Disabling idle IMU stops timer and cleanly restores persisted baseline once.
    vp_hid_set_idle_imu(false, 0.0, 52.0, 0.0);
    assert(!vp_hid_is_idle_imu_enabled());
    assert(gAttRestores == 1 && gGyroRestores == 1);
}

int main(void) {
    @autoreleasepool {
        test_touchscreen_metadata();
        test_rich_playback_and_imu_hooks();
        test_idle_imu_and_seamless_handoff();
        puts("Human touch HID, dynamic SenderID, touchscreen metadata and idle/coupled IMU hook tests passed");
    }
}
