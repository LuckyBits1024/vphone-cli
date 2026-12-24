/*
 * vphoned_touch — multi-finger digitizer injection.
 *
 * icli's `input.touch` carries a single finger, so a pinch (two fingers moving
 * together) cannot be expressed through it. This builds one hand event holding
 * several fingers and dispatches it, the shape WebKit's HIDEventGenerator and
 * TrollVNC's STHIDEventGenerator use.
 *
 * Every entry point is resolved with dlsym, so a base without the private
 * digitizer symbols still starts; injection then logs once and stays a no-op.
 *
 * Coordinates are normalized to 0..1 with the origin at the top-left, matching
 * what `GuestAPI` hands a gesture.
 */

#import "Include/VphonedNative.h"

#include <dlfcn.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>

typedef void *IOHIDEventSystemClientRef;
typedef void *IOHIDEventRef;
typedef double IOHIDFloat;

static IOHIDEventSystemClientRef (*pCreate)(CFAllocatorRef);
static void (*pSetSender)(IOHIDEventRef, uint64_t);
static void (*pDispatch)(IOHIDEventSystemClientRef, IOHIDEventRef);

static IOHIDEventRef (*pDigitizer)(CFAllocatorRef, uint64_t, uint32_t, uint32_t,
                                   uint32_t, uint32_t, uint32_t, IOHIDFloat,
                                   IOHIDFloat, IOHIDFloat, IOHIDFloat, IOHIDFloat,
                                   boolean_t, boolean_t, uint32_t);
static IOHIDEventRef (*pFinger)(CFAllocatorRef, uint64_t, uint32_t, uint32_t,
                                uint32_t, IOHIDFloat, IOHIDFloat, IOHIDFloat,
                                IOHIDFloat, IOHIDFloat, boolean_t, boolean_t, uint32_t);
static IOHIDEventRef (*pFingerQuality)(CFAllocatorRef, uint64_t, uint32_t, uint32_t,
                                       uint32_t, IOHIDFloat, IOHIDFloat, IOHIDFloat,
                                       IOHIDFloat, IOHIDFloat, IOHIDFloat, IOHIDFloat,
                                       IOHIDFloat, IOHIDFloat, IOHIDFloat,
                                       boolean_t, boolean_t, uint32_t);
static void (*pAppend)(IOHIDEventRef, IOHIDEventRef, uint32_t);
static void (*pSetInt)(IOHIDEventRef, uint32_t, int);
static IOHIDEventRef (*pKeyboard)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, boolean_t, uint32_t);
static CFArrayRef (*pCopyServices)(IOHIDEventSystemClientRef);
static CFTypeRef (*pCopyProperty)(const void *, CFStringRef);
static CFTypeRef (*pGetRegistryID)(const void *);
static kern_return_t (*pWaitUntil)(uint64_t) = mach_wait_until;

static IOHIDEventSystemClientRef gTouchClient;
static dispatch_queue_t gTouchQueue;
static bool gTouchUnavailableLogged;
static uint64_t gTouchSenderID;

static vp_motion_capture_fn pGyroCapture;
static vp_motion_publish_fn pGyroPublish;
static vp_motion_restore_fn pGyroRestore;
static vp_motion_capture_fn pAttitudeCapture;
static vp_motion_publish_fn pAttitudePublish;
static vp_motion_restore_fn pAttitudeRestore;

static pthread_mutex_t gIdleIMULock = PTHREAD_MUTEX_INITIALIZER;
static dispatch_queue_t gIdleIMUQueue;
static dispatch_source_t gIdleIMUTimer;
static bool gIdleIMUEnabled = false;
static bool gGestureIMUActive = false;
static double gIdleBaseRoll = 0.0;
static double gIdleBasePitch = 52.0;
static double gIdleBaseYaw = 0.0;
static double gIdleLastDRoll = 0.0;
static double gIdleLastDPitch = 0.0;
static double gIdleLastDYaw = 0.0;
static double gIdleStartSec = 0.0;
static double gIdlePrevSec = 0.0;
static uint64_t gIdleRngState = 0x517cc1b727220a95ULL;

static const uint64_t kFallbackSenderID = 0x8000000817319372ULL;

static double idle_next_signed(uint64_t *state) {
    uint64_t x = *state;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    *state = x;
    uint64_t r = x * 0x2545F4914F6CDD1DULL;
    // Uniform in [-1, 1], averaged twice for triangular ~Gaussian micro-noise.
    double a = ((double)(r >> 11) * (1.0 / (double)(1ULL << 53))) * 2.0 - 1.0;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    *state = x;
    uint64_t r2 = x * 0x2545F4914F6CDD1DULL;
    double b = ((double)(r2 >> 11) * (1.0 / (double)(1ULL << 53))) * 2.0 - 1.0;
    return 0.5 * (a + b);
}

static double monotonic_seconds(void) {
    static mach_timebase_info_data_t tb = {0, 0};
    if (tb.numer == 0) mach_timebase_info(&tb);
    uint64_t ticks = mach_absolute_time();
    return ((double)ticks * (double)tb.numer) / ((double)tb.denom * 1e9);
}

/// Emit one smooth handheld idle micro-motion sample (breathing sway + MEMS
/// noise floor) without touching CFPreferences. Skipped while a gesture owns IMU.
static void vp_hid_publish_idle_imu_sample(void) {
    if (!pAttitudePublish && !pGyroPublish) return;

    double now = monotonic_seconds();
    double baseRoll, basePitch, baseYaw;
    double dRoll, dPitch, dYaw;
    double gx, gy, gz, ax, ay, az;

    pthread_mutex_lock(&gIdleIMULock);
    if (!gIdleIMUEnabled || gGestureIMUActive) {
        pthread_mutex_unlock(&gIdleIMULock);
        return;
    }
    if (gIdleStartSec <= 0.0) {
        gIdleStartSec = now;
        gIdlePrevSec = now - 0.033;
    }
    double t = now - gIdleStartSec;
    double dt = fmax(0.010, fmin(0.250, now - gIdlePrevSec));
    gIdlePrevSec = now;

    // Slow respiratory sway (~0.24 Hz, ~0.39 Hz) + subtle handheld tremor (~1.7 Hz, ~3.1 Hz).
    dPitch = 0.20 * sin(2.0 * M_PI * 0.24 * t + 0.4)
           + 0.09 * sin(2.0 * M_PI * 1.73 * t + 1.1)
           + 0.03 * sin(2.0 * M_PI * 3.11 * t + 2.3);
    dRoll  = 0.16 * sin(2.0 * M_PI * 0.31 * t + 1.9)
           + 0.08 * sin(2.0 * M_PI * 1.41 * t + 0.2)
           + 0.03 * sin(2.0 * M_PI * 2.87 * t + 0.8);
    dYaw   = 0.10 * sin(2.0 * M_PI * 0.19 * t + 2.7)
           + 0.04 * sin(2.0 * M_PI * 1.18 * t + 1.5);

    double deg2rad = M_PI / 180.0;
    gx = ((dPitch - gIdleLastDPitch) * deg2rad) / dt + 0.006 * idle_next_signed(&gIdleRngState);
    gy = ((dRoll  - gIdleLastDRoll)  * deg2rad) / dt + 0.006 * idle_next_signed(&gIdleRngState);
    gz = ((dYaw   - gIdleLastDYaw)   * deg2rad) / dt + 0.004 * idle_next_signed(&gIdleRngState);

    ax = 0.004 * idle_next_signed(&gIdleRngState);
    ay = 0.004 * idle_next_signed(&gIdleRngState);
    az = 0.005 * idle_next_signed(&gIdleRngState);

    gIdleLastDRoll = dRoll;
    gIdleLastDPitch = dPitch;
    gIdleLastDYaw = dYaw;
    baseRoll = gIdleBaseRoll;
    basePitch = gIdleBasePitch;
    baseYaw = gIdleBaseYaw;
    pthread_mutex_unlock(&gIdleIMULock);

    VPMotionBaseline baseline = {0};
    if (pGyroCapture) pGyroCapture(&baseline);
    if (pAttitudeCapture) pAttitudeCapture(&baseline);
    if (!baseline.attitude_enabled) {
        baseline.attitude_enabled = true;
        baseline.roll = baseRoll;
        baseline.pitch = basePitch;
        baseline.yaw = baseYaw;
    }

    if (pAttitudePublish) {
        pAttitudePublish(&baseline, dRoll, dPitch, dYaw, gx, gy, gz, ax, ay, az);
    }
    if (pGyroPublish) {
        pGyroPublish(&baseline, dRoll, dPitch, dYaw, gx, gy, gz, ax, ay, az);
    }
}

bool vp_hid_is_idle_imu_enabled(void) {
    pthread_mutex_lock(&gIdleIMULock);
    bool enabled = gIdleIMUEnabled;
    pthread_mutex_unlock(&gIdleIMULock);
    return enabled;
}

void vp_hid_set_idle_imu(bool enabled, double base_roll, double base_pitch, double base_yaw) {
    bool shouldRestore = false;
    bool shouldEmitNow = false;

    pthread_mutex_lock(&gIdleIMULock);
    gIdleBaseRoll = isfinite(base_roll) ? fmax(-180.0, fmin(180.0, base_roll)) : 0.0;
    gIdleBasePitch = isfinite(base_pitch) ? fmax(-90.0, fmin(90.0, base_pitch)) : 52.0;
    gIdleBaseYaw = isfinite(base_yaw) ? fmax(-180.0, fmin(180.0, base_yaw)) : 0.0;

    if (enabled) {
        if (!gIdleIMUEnabled) {
            gIdleIMUEnabled = true;
            gIdleStartSec = monotonic_seconds();
            gIdlePrevSec = gIdleStartSec - 0.033;
            gIdleLastDRoll = 0.0;
            gIdleLastDPitch = 0.0;
            gIdleLastDYaw = 0.0;
            gIdleRngState ^= mach_absolute_time() | 1ULL;
        }
        if (!gIdleIMUQueue) {
            gIdleIMUQueue = dispatch_queue_create("com.vphone.vphoned.imu.idle", DISPATCH_QUEUE_SERIAL);
        }
        if (!gIdleIMUTimer) {
            gIdleIMUTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gIdleIMUQueue);
            dispatch_source_set_timer(gIdleIMUTimer,
                                      dispatch_time(DISPATCH_TIME_NOW, 33 * NSEC_PER_MSEC),
                                      33 * NSEC_PER_MSEC,
                                      4 * NSEC_PER_MSEC);
            dispatch_source_set_event_handler(gIdleIMUTimer, ^{
                @autoreleasepool { vp_hid_publish_idle_imu_sample(); }
            });
            dispatch_resume(gIdleIMUTimer);
        }
        shouldEmitNow = !gGestureIMUActive;
    } else {
        bool wasEnabled = gIdleIMUEnabled;
        gIdleIMUEnabled = false;
        if (gIdleIMUTimer) {
            dispatch_source_cancel(gIdleIMUTimer);
            gIdleIMUTimer = nil;
        }
        shouldRestore = wasEnabled && !gGestureIMUActive;
    }
    pthread_mutex_unlock(&gIdleIMULock);

    if (shouldEmitNow) {
        vp_hid_publish_idle_imu_sample();
    } else if (shouldRestore) {
        VPMotionBaseline baseline = {0};
        if (pGyroCapture) pGyroCapture(&baseline);
        if (pAttitudeCapture) pAttitudeCapture(&baseline);
        if (pGyroRestore) pGyroRestore(&baseline);
        if (pAttitudeRestore) pAttitudeRestore(&baseline);
    }
}

void vp_hid_register_gyro_hooks(vp_motion_capture_fn capture,
                                vp_motion_publish_fn publish,
                                vp_motion_restore_fn restore) {
    pGyroCapture = capture;
    pGyroPublish = publish;
    pGyroRestore = restore;
}

void vp_hid_register_attitude_hooks(vp_motion_capture_fn capture,
                                    vp_motion_publish_fn publish,
                                    vp_motion_restore_fn restore) {
    pAttitudeCapture = capture;
    pAttitudePublish = publish;
    pAttitudeRestore = restore;
}

NSDictionary<NSString *, id> *vp_hid_input_devices(void) {
    void *ioKit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
    IOHIDEventSystemClientRef (*create)(CFAllocatorRef) = ioKit ? dlsym(ioKit, "IOHIDEventSystemClientCreate") : NULL;
    CFArrayRef (*copyServices)(IOHIDEventSystemClientRef) = ioKit ? dlsym(ioKit, "IOHIDEventSystemClientCopyServices") : NULL;
    CFTypeRef (*copyProperty)(const void *, CFStringRef) = ioKit ? dlsym(ioKit, "IOHIDServiceClientCopyProperty") : NULL;
    CFTypeRef (*registryID)(const void *) = ioKit ? dlsym(ioKit, "IOHIDServiceClientGetRegistryID") : NULL;
    if (!create || !copyServices || !copyProperty) return @{@"available": @NO, @"reason": @"HID service APIs unavailable"};
    IOHIDEventSystemClientRef client = create(kCFAllocatorDefault);
    if (!client) return @{@"available": @NO, @"reason": @"HID read client unavailable"};
    CFArrayRef services = copyServices(client);
    NSMutableArray *rows = [NSMutableArray array];
    NSArray *keys = @[@"Product", @"Transport", @"VendorID", @"ProductID", @"PrimaryUsagePage", @"PrimaryUsage",
        @"DeviceUsagePairs", @"DisplayIntegrated", @"DisplayID", @"DisplayIdentifier", @"DisplayUUID",
        @"PixelWidth", @"PixelHeight", @"DigitizerSurfaceDimensions", @"DisplaySurfaceDimensions",
        @"DigitizerSurfaceWidth", @"DigitizerSurfaceHeight", @"PhysicalMaxX", @"PhysicalMaxY",
        @"LogicalMaxX", @"LogicalMaxY", @"MinX", @"MinY", @"MaxX", @"MaxY", @"ReportDescriptor"];
    for (CFIndex index = 0; services && index < CFArrayGetCount(services) && index < 64; index++) {
        const void *service = CFArrayGetValueAtIndex(services, index);
        NSMutableDictionary *row = [NSMutableDictionary dictionaryWithObject:@(index) forKey:@"index"];
        CFTypeRef identifier = registryID ? registryID(service) : NULL;
        if (identifier && CFGetTypeID(identifier) == CFNumberGetTypeID()) row[@"registryID"] = (__bridge NSNumber *)identifier;
        for (NSString *key in keys) {
            CFTypeRef copied = copyProperty(service, (__bridge CFStringRef)key);
            if (!copied) continue;
            id value = CFBridgingRelease(copied);
            if ([value isKindOfClass:NSData.class]) {
                NSData *data = value;
                row[key] = @{@"byteCount": @(data.length), @"base64": [[data subdataWithRange:NSMakeRange(0, MIN(data.length, 4096))] base64EncodedStringWithOptions:0]};
            } else if ([NSJSONSerialization isValidJSONObject:@[value]]) row[key] = value;
        }
        [rows addObject:row];
    }
    NSUInteger count = services ? (NSUInteger)CFArrayGetCount(services) : 0;
    if (services) CFRelease(services);
    CFRelease(client);
    return @{@"available": @YES, @"serviceCount": @(count), @"services": rows};
}

// Digitizer event-mask bits and transducer types (IOHIDEventTypes.h).
#define VP_DIG_RANGE 0x00000001u
#define VP_DIG_TOUCH 0x00000002u
#define VP_DIG_POSITION 0x00000004u
#define VP_DIG_IDENTITY 0x00000020u
// Edge flags as touch firmware reports them for a touch that starts at a screen
// edge. UIKit (_UIEventHIDTouchEdgeTypeForHIDEvent) maps 0x800 to edge type 1,
// which UIScreenEdgePanGestureRecognizer requires to begin, and bits 24-27 to
// the edge aim (1 bottom, 2 top, 4 right, 8 left). Without them SpringBoard's
// bottom-edge home gesture (and Control Center / Notification Center from the
// top) never starts. The VZ USB touchscreen reports none of this: its HID
// report has only index, range, touch, x and y per finger.
#define VP_DIG_FROM_EDGE 0x00000800u
#define VP_DIG_AIM_SHIFT 24
#define VP_TRANSDUCER_HAND 1
// kIOHIDEventFieldDigitizerIsDisplayIntegrated: (kIOHIDEventTypeDigitizer << 16) | offset.
#define VP_FIELD_IS_DISPLAY_INTEGRATED ((((uint32_t)11) << 16) | 25)

bool vp_hid_load(void) {
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    static bool symbolsFatal = false;
    static void *ioKit = NULL;

    pthread_mutex_lock(&lock);
    if (gTouchClient) {
        pthread_mutex_unlock(&lock);
        return true;
    }
    if (symbolsFatal) {
        pthread_mutex_unlock(&lock);
        return false;
    }
    if (!ioKit) {
        ioKit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
        if (!ioKit) {
            NSLog(@"vphoned: dlopen IOKit failed, touch injection disabled");
            symbolsFatal = true;
            pthread_mutex_unlock(&lock);
            return false;
        }

        pCreate = dlsym(ioKit, "IOHIDEventSystemClientCreate");
        pSetSender = dlsym(ioKit, "IOHIDEventSetSenderID");
        pDispatch = dlsym(ioKit, "IOHIDEventSystemClientDispatchEvent");
        pDigitizer = dlsym(ioKit, "IOHIDEventCreateDigitizerEvent");
        pFinger = dlsym(ioKit, "IOHIDEventCreateDigitizerFingerEvent");
        pFingerQuality = dlsym(ioKit, "IOHIDEventCreateDigitizerFingerEventWithQuality");
        pAppend = dlsym(ioKit, "IOHIDEventAppendEvent");
        pSetInt = dlsym(ioKit, "IOHIDEventSetIntegerValue");
        pKeyboard = dlsym(ioKit, "IOHIDEventCreateKeyboardEvent");
        pCopyServices = dlsym(ioKit, "IOHIDEventSystemClientCopyServices");
        pCopyProperty = dlsym(ioKit, "IOHIDServiceClientCopyProperty");
        pGetRegistryID = dlsym(ioKit, "IOHIDServiceClientGetRegistryID");

        if (!pCreate || !pSetSender || !pDispatch || !pDigitizer || !pFinger || !pAppend || !pSetInt) {
            NSLog(@"vphoned: digitizer symbols missing, touch injection disabled");
            symbolsFatal = true;
            pthread_mutex_unlock(&lock);
            return false;
        }
    }

    // Retryable on subsequent calls if backboardd's HID event system is still
    // starting up early in boot.
    IOHIDEventSystemClientRef client = pCreate(kCFAllocatorDefault);
    if (!client) {
        NSLog(@"vphoned: IOHIDEventSystemClientCreate returned NULL");
        pthread_mutex_unlock(&lock);
        return false;
    }

    if (!gTouchQueue) {
        dispatch_queue_attr_t attributes = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        gTouchQueue = dispatch_queue_create("com.vphone.vphoned.touch", attributes);
    }
    gTouchClient = client;
    pthread_mutex_unlock(&lock);
    return true;
}

/// Resolve the registry ID of the guest's built-in touchscreen HID service
/// (Digitizer page 13, usage 4) so injected touch events carry the real service
/// sender ID instead of a hardcoded open-source constant.
static uint64_t resolve_touch_sender_id(void) {
    if (gTouchSenderID != 0) return gTouchSenderID;
    if (!gTouchClient || !pCopyServices || !pCopyProperty || !pGetRegistryID) {
        return kFallbackSenderID;
    }
    CFArrayRef services = pCopyServices(gTouchClient);
    if (!services) return kFallbackSenderID;

    uint64_t fallbackTouchID = 0;
    uint64_t preferredID = 0;
    CFIndex count = CFArrayGetCount(services);
    for (CFIndex index = 0; index < count && index < 64; index++) {
        const void *service = CFArrayGetValueAtIndex(services, index);
        NSNumber *page = CFBridgingRelease(pCopyProperty(service, CFSTR("PrimaryUsagePage")));
        NSNumber *usage = CFBridgingRelease(pCopyProperty(service, CFSTR("PrimaryUsage")));
        if (![page isKindOfClass:NSNumber.class] || ![usage isKindOfClass:NSNumber.class] ||
            page.unsignedIntValue != 13 || usage.unsignedIntValue != 4) {
            continue;
        }
        CFTypeRef rawID = pGetRegistryID(service);
        if (!rawID || CFGetTypeID(rawID) != CFNumberGetTypeID()) continue;
        uint64_t candidate = [(__bridge NSNumber *)rawID unsignedLongLongValue];
        if (candidate == 0) continue;
        if (fallbackTouchID == 0) fallbackTouchID = candidate;
        NSNumber *integrated = CFBridgingRelease(pCopyProperty(service, CFSTR("DisplayIntegrated")));
        if ([integrated isKindOfClass:NSNumber.class] && integrated.boolValue) {
            preferredID = candidate;
            break;
        }
    }
    CFRelease(services);
    uint64_t resolved = preferredID ? preferredID : fallbackTouchID;
    if (resolved != 0) {
        gTouchSenderID = resolved;
        return resolved;
    }
    return kFallbackSenderID;
}

bool vp_hid_keyboard_hold(uint16_t page, uint16_t usage, bool down) {
    if (!vp_hid_load() || !pKeyboard) return false;
    IOHIDEventRef event = pKeyboard(kCFAllocatorDefault, mach_absolute_time(), page, usage, down, 0);
    if (!event) return false;
    // The same built-in marker and sender as IcliKit's ordinary key events.
    pSetInt(event, 4, 1);
    // kIOHIDEventFieldKeyboardLongPress. SBHPIOHID reads this field for Center.
    pSetInt(event, (3u << 16) | 5u, 1);
    pSetSender(event, kFallbackSenderID);
    // Input RPCs are ordered; finish dispatch before acknowledging the hold.
    dispatch_sync(gTouchQueue, ^{ pDispatch(gTouchClient, event); });
    CFRelease(event);
    return true;
}

// One hand event carrying `count` fingers, dispatched as a single gesture.
static void dispatch_digitizer_points(const double *xs, const double *ys,
                                      int count, boolean_t range, boolean_t touch,
                                      uint32_t mask) {
    if (!gTouchClient || !pDigitizer || !pFinger || !pAppend || !pSetInt || count <= 0) return;

    uint64_t timestamp = mach_absolute_time();
    IOHIDEventRef hand = pDigitizer(kCFAllocatorDefault, timestamp, VP_TRANSDUCER_HAND,
                                    0, 0, mask, 0, xs[0], ys[0], 0, 0, 0, range, touch, 0);
    if (!hand) return;
    pSetInt(hand, VP_FIELD_IS_DISPLAY_INTEGRATED, 1);

    for (int index = 0; index < count; index++) {
        // Finger 0 keeps index 1 / identity 2 so the single-finger path is
        // unchanged; extra fingers carry their own identity so the guest tracks
        // them as separate touches instead of collapsing them into one.
        IOHIDEventRef finger = pFinger(kCFAllocatorDefault, timestamp, (uint32_t)(index + 1),
                                       (uint32_t)(index + 2), mask, xs[index], ys[index],
                                       0, 0, 0, range, touch, 0);
        if (!finger) continue;
        pSetInt(finger, VP_FIELD_IS_DISPLAY_INTEGRATED, 1);
        pAppend(hand, finger, 0);
        CFRelease(finger);
    }

    IOHIDEventRef strong = (IOHIDEventRef)CFRetain(hand);
    dispatch_async(gTouchQueue, ^{
        pSetSender(strong, resolve_touch_sender_id());
        pDispatch(gTouchClient, strong);
        CFRelease(strong);
    });
    CFRelease(hand);
}

void vp_hid_touch2(int phase, double x1, double y1, double x2, double y2) {
    if (!gTouchClient) {
        if (!vp_hid_load() && !gTouchUnavailableLogged) {
            gTouchUnavailableLogged = true;
            NSLog(@"vphoned: two-finger injection unavailable on this base");
        }
        if (!gTouchClient) return;
    }

    const double xs[2] = {x1, x2};
    const double ys[2] = {y1, y2};
    switch (phase) {
        case 0: // down
            dispatch_digitizer_points(xs, ys, 2, 1, 1, VP_DIG_TOUCH | VP_DIG_IDENTITY);
            break;
        case 1: // move
            dispatch_digitizer_points(xs, ys, 2, 1, 1, VP_DIG_POSITION);
            break;
        case 3: // up
        default:
            dispatch_digitizer_points(xs, ys, 2, 0, 0, VP_DIG_TOUCH | VP_DIG_IDENTITY);
            break;
    }
}

// Host edge code (`_VZTouch` swipeAim: 1 top, 2 bottom, 4 right, 8 left) to the
// HID edge flags, kept for the whole touch like real firmware does.
static uint32_t edge_flags(int edge) {
    uint32_t aim = 0;
    if (edge & 1) aim |= 2; // top
    if (edge & 2) aim |= 1; // bottom
    if (edge & 4) aim |= 4; // right
    if (edge & 8) aim |= 8; // left
    return aim ? (VP_DIG_FROM_EDGE | (aim << VP_DIG_AIM_SHIFT)) : 0;
}

void vp_hid_touch_edge(int phase, double x, double y, int edge) {
    if (!gTouchClient) {
        if (!vp_hid_load() && !gTouchUnavailableLogged) {
            gTouchUnavailableLogged = true;
            NSLog(@"vphoned: edge touch injection unavailable on this base");
        }
        if (!gTouchClient) return;
    }

    const uint32_t flags = edge_flags(edge);
    const double xs[1] = {x};
    const double ys[1] = {y};
    switch (phase) {
        case 0: // down
            dispatch_digitizer_points(xs, ys, 1, 1, 1, VP_DIG_TOUCH | VP_DIG_IDENTITY | flags);
            break;
        case 1: // move
            dispatch_digitizer_points(xs, ys, 1, 1, 1, VP_DIG_POSITION | flags);
            break;
        case 3: // up
        default:
            dispatch_digitizer_points(xs, ys, 1, 0, 0, VP_DIG_TOUCH | VP_DIG_IDENTITY | flags);
            break;
    }
}

/// Dispatch one rich single-finger digitizer event synchronously on `gTouchQueue`.
static void dispatch_rich_finger_sample(const VPTouchSample *sample, uint64_t timestamp, uint64_t senderID) {
    if (!gTouchClient || !pDigitizer || !pFinger || !pAppend || !pSetInt || !pSetSender || !pDispatch) return;

    boolean_t range = 0;
    boolean_t touch = 0;
    uint32_t mask = edge_flags(sample->edge);
    switch (sample->phase) {
        case 0: // down
            range = 1;
            touch = 1;
            mask |= VP_DIG_TOUCH | VP_DIG_IDENTITY;
            break;
        case 1: // move
            range = 1;
            touch = 1;
            mask |= VP_DIG_POSITION;
            break;
        case 3: // up
        default:
            range = 0;
            touch = 0;
            mask |= VP_DIG_TOUCH | VP_DIG_IDENTITY;
            break;
    }

    double pressure = touch ? fmax(0.0, fmin(1.0, sample->pressure)) : 0.0;
    IOHIDEventRef hand = pDigitizer(kCFAllocatorDefault, timestamp, VP_TRANSDUCER_HAND,
                                    0, 0, mask, 0, sample->x, sample->y, 0.0,
                                    pressure, sample->twist, range, touch, 0);
    if (!hand) return;
    pSetInt(hand, VP_FIELD_IS_DISPLAY_INTEGRATED, 1);

    IOHIDEventRef finger = NULL;
    bool hasRichFields = sample->major_radius > 0.0 || sample->minor_radius > 0.0 ||
                         sample->pressure > 0.0 || sample->quality > 0.0 ||
                         sample->density > 0.0 || sample->irregularity > 0.0;
    if (pFingerQuality && hasRichFields) {
        double majorR = sample->major_radius > 0.0 ? sample->major_radius : (touch ? 5.2 : 0.0);
        double minorR = sample->minor_radius > 0.0 ? sample->minor_radius : (majorR * 0.86);
        double quality = sample->quality > 0.0 ? sample->quality : (touch ? 0.92 : 0.72);
        double density = sample->density > 0.0 ? sample->density : (touch ? 0.84 : 0.0);
        double irregularity = sample->irregularity > 0.0 ? sample->irregularity : (touch ? 0.11 : 0.0);
        finger = pFingerQuality(kCFAllocatorDefault, timestamp, 1, 2, mask,
                                sample->x, sample->y, 0.0,
                                pressure, sample->twist,
                                minorR, majorR, quality, density, irregularity,
                                range, touch, 0);
    } else {
        finger = pFinger(kCFAllocatorDefault, timestamp, 1, 2, mask,
                         sample->x, sample->y, 0.0,
                         pressure, sample->twist, range, touch, 0);
    }
    if (finger) {
        pSetInt(finger, VP_FIELD_IS_DISPLAY_INTEGRATED, 1);
        pAppend(hand, finger, 0);
        CFRelease(finger);
    }
    pSetSender(hand, senderID);
    pDispatch(gTouchClient, hand);
    CFRelease(hand);
}

bool vp_hid_play_touch_samples(const VPTouchSample *samples, size_t count, bool couple_imu) {
    if (!samples || count == 0 || count > 20000) return false;

    bool hasTouch = false;
    for (size_t i = 0; i < count; i++) {
        if (samples[i].phase >= 0) {
            hasTouch = true;
            break;
        }
    }

    if (hasTouch && !gTouchClient) {
        if (!vp_hid_load() && !gTouchUnavailableLogged) {
            gTouchUnavailableLogged = true;
            NSLog(@"vphoned: rich touch playback unavailable on this base");
        }
        if (!gTouchClient) return false;
    }
    if (!gTouchQueue) {
        dispatch_queue_attr_t attributes = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        gTouchQueue = dispatch_queue_create("com.vphone.vphoned.touch", attributes);
    }

    mach_timebase_info_data_t timebase = {0, 0};
    mach_timebase_info(&timebase);
    double ticksPerMs = (timebase.numer > 0)
        ? (1000000.0 * (double)timebase.denom) / (double)timebase.numer
        : 1000000.0;

    dispatch_sync(gTouchQueue, ^{
        uint64_t senderID = hasTouch ? resolve_touch_sender_id() : kFallbackSenderID;
        bool anyIMU = false;
        if (couple_imu && (pGyroPublish || pAttitudePublish)) {
            for (size_t i = 0; i < count; i++) {
                if (samples[i].has_imu) {
                    anyIMU = true;
                    break;
                }
            }
        }

        VPMotionBaseline baseline = {0};
        if (anyIMU) {
            pthread_mutex_lock(&gIdleIMULock);
            gGestureIMUActive = true;
            bool idleWasActive = gIdleIMUEnabled;
            double seedRoll = gIdleBaseRoll + (idleWasActive ? gIdleLastDRoll : 0.0);
            double seedPitch = gIdleBasePitch + (idleWasActive ? gIdleLastDPitch : 0.0);
            double seedYaw = gIdleBaseYaw + (idleWasActive ? gIdleLastDYaw : 0.0);
            pthread_mutex_unlock(&gIdleIMULock);

            if (pGyroCapture) pGyroCapture(&baseline);
            if (pAttitudeCapture) pAttitudeCapture(&baseline);
            if (!baseline.attitude_enabled) {
                baseline.attitude_enabled = true;
                baseline.roll = seedRoll;
                baseline.pitch = seedPitch;
                baseline.yaw = seedYaw;
            }
        }

        uint64_t startTick = mach_absolute_time();
        double prevOffsetMs = 0.0;

        for (size_t i = 0; i < count; i++) {
            const VPTouchSample *sample = &samples[i];
            double offsetMs = isfinite(sample->offset_ms) ? sample->offset_ms : prevOffsetMs;
            if (offsetMs < prevOffsetMs) offsetMs = prevOffsetMs;
            prevOffsetMs = offsetMs;

            if (offsetMs > 0.0 && pWaitUntil) {
                uint64_t targetTick = startTick + (uint64_t)llround(offsetMs * ticksPerMs);
                if (targetTick > mach_absolute_time()) {
                    pWaitUntil(targetTick);
                }
            }

            uint64_t now = mach_absolute_time();
            if (anyIMU && sample->has_imu) {
                if (pAttitudePublish) {
                    pAttitudePublish(&baseline,
                                     sample->roll_delta, sample->pitch_delta, sample->yaw_delta,
                                     sample->gyro_x, sample->gyro_y, sample->gyro_z,
                                     sample->accel_x, sample->accel_y, sample->accel_z);
                }
                if (pGyroPublish) {
                    pGyroPublish(&baseline,
                                 sample->roll_delta, sample->pitch_delta, sample->yaw_delta,
                                 sample->gyro_x, sample->gyro_y, sample->gyro_z,
                                 sample->accel_x, sample->accel_y, sample->accel_z);
                }
            }

            if (sample->phase >= 0) {
                dispatch_rich_finger_sample(sample, now, senderID);
            }
        }

        if (anyIMU) {
            pthread_mutex_lock(&gIdleIMULock);
            gGestureIMUActive = false;
            bool stillIdle = gIdleIMUEnabled;
            pthread_mutex_unlock(&gIdleIMULock);

            if (stillIdle) {
                // Keep CoreMotion streams continuously active with zero step jump.
                vp_hid_publish_idle_imu_sample();
            } else {
                if (pGyroRestore) pGyroRestore(&baseline);
                if (pAttitudeRestore) pAttitudeRestore(&baseline);
            }
        }
    });

    return true;
}
