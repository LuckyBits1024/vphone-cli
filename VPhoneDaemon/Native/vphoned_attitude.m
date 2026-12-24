#import "Include/VphonedNative.h"
#import "../../VPhoneGuestComponents/Attitude/VPhoneAltimeterState.h"
#import "../../VPhoneGuestComponents/Attitude/VPhoneAttitudeState.h"
#import "../../VPhoneGuestComponents/Gyroscope/VPhoneGyroscopeState.h"
#include <simd/simd.h>
#include <notify.h>
#include <pthread.h>
#include <unistd.h>

static pthread_mutex_t g_attitude_lock = PTHREAD_MUTEX_INITIALIZER;
static BOOL g_attitude_loaded = NO;
static VPhoneAttitudeState g_attitude_cached = {0};
static VPhoneGyroscopeState g_linear_cached = {0};
static VPhoneGyroscopeState g_field_cached = {NO, 20, 0, -40};
static VPhonePressure g_pressure_cached = {0};
static BOOL g_attitude_prefs_dirty = NO;
static BOOL g_attitude_flush_scheduled = NO;

static dispatch_queue_t attitudeFlushQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.vphone.vphoned.attitude.prefs", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static void scheduleAttitudePrefsFlushLocked(void) {
    g_attitude_prefs_dirty = YES;
    if (g_attitude_flush_scheduled) return;
    g_attitude_flush_scheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC), attitudeFlushQueue(), ^{
        pthread_mutex_lock(&g_attitude_lock);
        g_attitude_flush_scheduled = NO;
        BOOL dirty = g_attitude_prefs_dirty;
        g_attitude_prefs_dirty = NO;
        VPhoneAttitudeState att = g_attitude_cached;
        VPhoneGyroscopeState lin = g_linear_cached;
        VPhoneGyroscopeState fld = g_field_cached;
        VPhonePressure prs = g_pressure_cached;
        pthread_mutex_unlock(&g_attitude_lock);
        if (!dirty) return;
        @autoreleasepool {
            NSDictionary *attDict = VPhoneAttitudeEncode(att);
            NSDictionary *linDict = VPhoneGyroscopeEncode(lin);
            NSDictionary *fldDict = VPhoneGyroscopeEncode(fld);
            NSDictionary *prsDict = @{@"enabled": @(prs.enabled), @"pressure_hpa": @(prs.hpa)};
            CFPreferencesSetValue(CFSTR(VP_ATTITUDE_CONFIGURATION), (__bridge CFDictionaryRef)attDict,
                                  CFSTR(VP_ATTITUDE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
            CFPreferencesSetValue(CFSTR("VPhoneLinearAcceleration"), (__bridge CFDictionaryRef)linDict,
                                  CFSTR(VP_ATTITUDE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
            CFPreferencesSetValue(CFSTR("VPhoneMagneticField"), (__bridge CFDictionaryRef)fldDict,
                                  CFSTR(VP_ATTITUDE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
            CFPreferencesSetValue(CFSTR("VPhoneBarometer"), (__bridge CFDictionaryRef)prsDict,
                                  CFSTR(VP_ATTITUDE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
            CFPreferencesSynchronize(CFSTR(VP_ATTITUDE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
        }
    });
}

static BOOL publishPressure(VPhonePressure state, BOOL post) {
    static int token, status;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ status = notify_register_check(VP_PRESSURE_NOTIFICATION, &token); });
    return status == NOTIFY_STATUS_OK &&
        notify_set_state(token, VPhonePressurePack(state)) == NOTIFY_STATUS_OK &&
        (!post || notify_post(VP_PRESSURE_NOTIFICATION) == NOTIFY_STATUS_OK);
}

static VPhonePressure readPressureFromPrefs(void) {
    id stored = CFBridgingRelease(CFPreferencesCopyValue(CFSTR("VPhoneBarometer"),
        CFSTR(VP_ATTITUDE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost));
    return VPhonePressureDecode(stored);
}

static CFStringRef vectorKey(bool magnetic) {
    return magnetic ? CFSTR("VPhoneMagneticField") : CFSTR("VPhoneLinearAcceleration");
}

static BOOL publishVector(bool magnetic, VPhoneGyroscopeState value, BOOL post) {
    static int tokens[2], status[2];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        status[0] = notify_register_check(VP_LINEAR_NOTIFICATION, &tokens[0]);
        status[1] = notify_register_check(VP_FIELD_NOTIFICATION, &tokens[1]);
    });
    return status[magnetic] == NOTIFY_STATUS_OK &&
        notify_set_state(tokens[magnetic], VPhoneGyroscopePack(value)) == NOTIFY_STATUS_OK &&
        (!post || notify_post(magnetic ? VP_FIELD_NOTIFICATION : VP_LINEAR_NOTIFICATION) == NOTIFY_STATUS_OK);
}

static VPhoneGyroscopeState readVectorFromPrefs(bool magnetic) {
    id stored = CFBridgingRelease(CFPreferencesCopyValue(vectorKey(magnetic),
        CFSTR(VP_ATTITUDE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost));
    VPhoneGyroscopeState value;
    if (!VPhoneMotionVectorDecode(stored, magnetic ? 1000 : 16, &value) && magnetic)
        return (VPhoneGyroscopeState){NO, 20, 0, -40};
    return value;
}

static VPhoneAttitudeState readAttitudeFromPrefs(void) {
    id value = CFBridgingRelease(CFPreferencesCopyValue(CFSTR(VP_ATTITUDE_CONFIGURATION),
        CFSTR(VP_ATTITUDE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost));
    VPhoneAttitudeState state;
    VPhoneAttitudeDecode(value, &state);
    return state;
}

static void ensureAttitudeLoadedLocked(void) {
    if (g_attitude_loaded) return;
    CFPreferencesSynchronize(CFSTR(VP_ATTITUDE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
    g_attitude_cached = readAttitudeFromPrefs();
    g_linear_cached = readVectorFromPrefs(false);
    g_field_cached = readVectorFromPrefs(true);
    g_pressure_cached = readPressureFromPrefs();
    g_attitude_loaded = YES;
}

static BOOL VPhoneAttitudePublish(VPhoneAttitudeState state, BOOL post) {
    static int token, registration = NOTIFY_STATUS_FAILED;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ registration = notify_register_check(VP_ATTITUDE_NOTIFICATION, &token); });
    return registration == NOTIFY_STATUS_OK &&
           notify_set_state(token, VPhoneAttitudePack(state)) == NOTIFY_STATUS_OK &&
           (!post || notify_post(VP_ATTITUDE_NOTIFICATION) == NOTIFY_STATUS_OK);
}

NSDictionary *vp_altimeter_get(void) {
    pthread_mutex_lock(&g_attitude_lock);
    ensureAttitudeLoadedLocked();
    VPhonePressure state = g_pressure_cached;
    pthread_mutex_unlock(&g_attitude_lock);
    BOOL ready = publishPressure(state, NO) && access("/usr/lib/libvphoneattitude.dylib", R_OK) == 0;
    return @{@"enabled": @(state.enabled), @"pressure_hpa": @(state.hpa), @"provider_running": @(ready)};
}

BOOL vp_altimeter_set(double pressure, bool enabled) {
    if (!VPhonePressureValid(pressure)) return NO;
    VPhonePressure state = {enabled, pressure};
    pthread_mutex_lock(&g_attitude_lock);
    ensureAttitudeLoadedLocked();
    g_pressure_cached = state;
    scheduleAttitudePrefsFlushLocked();
    pthread_mutex_unlock(&g_attitude_lock);
    return publishPressure(state, YES);
}

NSDictionary *vp_vector_get(bool magnetic) {
    pthread_mutex_lock(&g_attitude_lock);
    ensureAttitudeLoadedLocked();
    VPhoneGyroscopeState value = magnetic ? g_field_cached : g_linear_cached;
    pthread_mutex_unlock(&g_attitude_lock);
    NSMutableDictionary *reply = [VPhoneGyroscopeEncode(value) mutableCopy];
    reply[@"units"] = magnetic ? @"µT" : @"g";
    reply[@"provider_running"] =
        publishVector(magnetic, value, NO) && access("/usr/lib/libvphoneattitude.dylib", R_OK) == 0 ? @YES : @NO;
    return reply;
}

BOOL vp_vector_set(bool magnetic, double x, double y, double z, bool enabled) {
    VPhoneGyroscopeState value = {enabled, x, y, z}, checked;
    NSDictionary *encoded = VPhoneGyroscopeEncode(value);
    if (!VPhoneMotionVectorDecode(encoded, magnetic ? 1000 : 16, &checked)) return NO;
    pthread_mutex_lock(&g_attitude_lock);
    ensureAttitudeLoadedLocked();
    if (magnetic) g_field_cached = value;
    else g_linear_cached = value;
    scheduleAttitudePrefsFlushLocked();
    pthread_mutex_unlock(&g_attitude_lock);
    return publishVector(magnetic, value, YES);
}

NSDictionary *vp_attitude_get(void) {
    pthread_mutex_lock(&g_attitude_lock);
    ensureAttitudeLoadedLocked();
    VPhoneAttitudeState state = g_attitude_cached;
    pthread_mutex_unlock(&g_attitude_lock);
    VPhoneAttitudePublish(state, NO);
    NSMutableDictionary *result = [VPhoneAttitudeEncode(state) mutableCopy];
    result[@"units"] = @"degrees";
    result[@"reference_frame"] = @"xArbitraryZVertical";
    result[@"provider_installed"] = @(access("/usr/lib/libvphoneattitude.dylib", R_OK) == 0);
    return result;
}

BOOL vp_attitude_set(double roll, double pitch, double yaw, bool enabled) {
    VPhoneAttitudeState state = {enabled, roll, pitch, yaw}, checked;
    NSDictionary *value = VPhoneAttitudeEncode(state);
    if (!VPhoneAttitudeDecode(value, &checked)) return NO;
    pthread_mutex_lock(&g_attitude_lock);
    ensureAttitudeLoadedLocked();
    g_attitude_cached = state;
    scheduleAttitudePrefsFlushLocked();
    pthread_mutex_unlock(&g_attitude_lock);
    return VPhoneAttitudePublish(state, YES);
}

static void attitude_capture_baseline(VPMotionBaseline *baseline) {
    pthread_mutex_lock(&g_attitude_lock);
    ensureAttitudeLoadedLocked();
    VPhoneAttitudeState att = g_attitude_cached;
    VPhoneGyroscopeState lin = g_linear_cached;
    pthread_mutex_unlock(&g_attitude_lock);
    baseline->attitude_enabled = att.enabled ? true : false;
    baseline->roll = att.roll;
    baseline->pitch = att.pitch;
    baseline->yaw = att.yaw;
    baseline->linear_enabled = lin.enabled ? true : false;
    baseline->accel_x = lin.x;
    baseline->accel_y = lin.y;
    baseline->accel_z = lin.z;
}

static void attitude_publish_transient(const VPMotionBaseline *baseline,
                                       double d_roll, double d_pitch, double d_yaw,
                                       double d_gx, double d_gy, double d_gz,
                                       double d_ax, double d_ay, double d_az) {
    (void)d_gx; (void)d_gy; (void)d_gz;
    // When no explicit pose is active, use a natural handheld portrait tilt
    // (~52 deg pitch toward the viewer) so CoreMotion gravity stays realistic.
    double base_roll = baseline->attitude_enabled ? baseline->roll : 0.0;
    double base_pitch = baseline->attitude_enabled ? baseline->pitch : 52.0;
    double base_yaw = baseline->attitude_enabled ? baseline->yaw : 0.0;
    VPhoneAttitudeState att = {
        YES,
        fmax(-180.0, fmin(180.0, base_roll + d_roll)),
        fmax(-90.0, fmin(90.0, base_pitch + d_pitch)),
        fmax(-180.0, fmin(180.0, base_yaw + d_yaw)),
    };
    VPhoneAttitudePublish(att, YES);

    double bx = baseline->linear_enabled ? baseline->accel_x : 0.0;
    double by = baseline->linear_enabled ? baseline->accel_y : 0.0;
    double bz = baseline->linear_enabled ? baseline->accel_z : 0.0;
    VPhoneGyroscopeState lin = {
        YES,
        fmax(-16.0, fmin(16.0, bx + d_ax)),
        fmax(-16.0, fmin(16.0, by + d_ay)),
        fmax(-16.0, fmin(16.0, bz + d_az)),
    };
    publishVector(false, lin, YES);
}

static void attitude_restore_baseline(const VPMotionBaseline *baseline) {
    (void)baseline;
    pthread_mutex_lock(&g_attitude_lock);
    ensureAttitudeLoadedLocked();
    VPhoneAttitudeState att = g_attitude_cached;
    VPhoneGyroscopeState lin = g_linear_cached;
    pthread_mutex_unlock(&g_attitude_lock);
    VPhoneAttitudePublish(att, YES);
    publishVector(false, lin, YES);
}

// Re-seed notifyd after boot/daemon restart before any host editor is opened.
__attribute__((constructor)) static void VPhoneAttitudeInitialize(void) {
    @autoreleasepool {
        vp_hid_register_attitude_hooks(attitude_capture_baseline, attitude_publish_transient, attitude_restore_baseline);
        pthread_mutex_lock(&g_attitude_lock);
        ensureAttitudeLoadedLocked();
        VPhoneAttitudeState att = g_attitude_cached;
        VPhoneGyroscopeState lin = g_linear_cached;
        VPhoneGyroscopeState fld = g_field_cached;
        VPhonePressure prs = g_pressure_cached;
        pthread_mutex_unlock(&g_attitude_lock);
        VPhoneAttitudePublish(att, NO);
        publishVector(false, lin, NO);
        publishVector(true, fld, NO);
        publishPressure(prs, NO);
    }
}
