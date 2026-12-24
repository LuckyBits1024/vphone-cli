#import "Include/VphonedNative.h"
#import "../../VPhoneGuestComponents/Gyroscope/VPhoneGyroscopeState.h"
#include <errno.h>
#include <notify.h>
#include <pthread.h>
#include <signal.h>

static pthread_mutex_t g_gyro_lock = PTHREAD_MUTEX_INITIALIZER;
static BOOL g_gyro_loaded = NO;
static VPhoneGyroscopeState g_gyro_cached = {0};
static BOOL g_gyro_prefs_dirty = NO;
static BOOL g_gyro_flush_scheduled = NO;

static dispatch_queue_t gyroFlushQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.vphone.vphoned.gyro.prefs", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static void scheduleGyroPrefsFlushLocked(void) {
    g_gyro_prefs_dirty = YES;
    if (g_gyro_flush_scheduled) return;
    g_gyro_flush_scheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC), gyroFlushQueue(), ^{
        pthread_mutex_lock(&g_gyro_lock);
        g_gyro_flush_scheduled = NO;
        BOOL dirty = g_gyro_prefs_dirty;
        g_gyro_prefs_dirty = NO;
        VPhoneGyroscopeState state = g_gyro_cached;
        pthread_mutex_unlock(&g_gyro_lock);
        if (!dirty) return;
        @autoreleasepool {
            NSDictionary *value = VPhoneGyroscopeEncode(state);
            CFPreferencesSetValue(CFSTR(VP_GYRO_CONFIGURATION), (__bridge CFDictionaryRef)value,
                                  CFSTR(VP_GYRO_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
            CFPreferencesSynchronize(CFSTR(VP_GYRO_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
        }
    });
}

static id VPhoneGyroscopeRead(CFStringRef key) {
    return CFBridgingRelease(CFPreferencesCopyValue(key, CFSTR(VP_GYRO_DOMAIN), CFSTR("mobile"),
                                                  kCFPreferencesAnyHost));
}

static void ensureGyroLoadedLocked(void) {
    if (g_gyro_loaded) return;
    CFPreferencesSynchronize(CFSTR(VP_GYRO_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
    VPhoneGyroscopeState state;
    VPhoneGyroscopeDecode(VPhoneGyroscopeRead(CFSTR(VP_GYRO_CONFIGURATION)), &state);
    g_gyro_cached = state;
    g_gyro_loaded = YES;
}

static BOOL VPhoneGyroscopePublish(VPhoneGyroscopeState state, BOOL post) {
    static int token, registration = NOTIFY_STATUS_FAILED;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ registration = notify_register_check(VP_GYRO_NOTIFICATION, &token); });
    if (registration != NOTIFY_STATUS_OK ||
        notify_set_state(token, VPhoneGyroscopePack(state)) != NOTIFY_STATUS_OK)
        return NO;
    return !post || notify_post(VP_GYRO_NOTIFICATION) == NOTIFY_STATUS_OK;
}

NSDictionary *vp_gyro_get(void) {
    pthread_mutex_lock(&g_gyro_lock);
    ensureGyroLoadedLocked();
    VPhoneGyroscopeState state = g_gyro_cached;
    pthread_mutex_unlock(&g_gyro_lock);
    VPhoneGyroscopePublish(state, NO);
    NSMutableDictionary *result = [VPhoneGyroscopeEncode(state) mutableCopy];
    result[@"units"] = @"rad/s";
    CFPreferencesSynchronize(CFSTR(VP_GYRO_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
    id status = VPhoneGyroscopeRead(CFSTR(VP_GYRO_STATUS));
    if ([status isKindOfClass:NSDictionary.class] &&
        [status[@"updated_at"] isKindOfClass:NSNumber.class] &&
        [status[@"enumerated"] isKindOfClass:NSNumber.class]) {
        result[@"provider"] = status;
        double age = [NSDate date].timeIntervalSince1970 - [status[@"updated_at"] doubleValue];
        // The provider republishes every two seconds only while it dispatches
        // samples; idle, its status is as old as the last transition, and the
        // backboardd that wrote it must still be running instead.
        BOOL dispatching = [status[@"report_interval_us"] isKindOfClass:NSNumber.class] &&
                           [status[@"report_interval_us"] unsignedLongLongValue] > 0;
        BOOL alive = NO;
        if ([status[@"pid"] isKindOfClass:NSNumber.class]) {
            pid_t pid = [status[@"pid"] intValue];
            alive = pid > 1 && (kill(pid, 0) == 0 || errno == EPERM);
        }
        BOOL fresh = age >= 0 && age < 10;
        result[@"provider_running"] = @([status[@"enumerated"] boolValue] && alive && (fresh || !dispatching));
    } else {
        result[@"provider"] = NSNull.null;
        result[@"provider_running"] = @NO;
    }
    return result;
}

BOOL vp_gyro_set(double x, double y, double z, bool enabled) {
    VPhoneGyroscopeState state = {enabled, x, y, z}, checked;
    NSDictionary *value = VPhoneGyroscopeEncode(state);
    if (!VPhoneGyroscopeDecode(value, &checked))
        return NO;
    pthread_mutex_lock(&g_gyro_lock);
    ensureGyroLoadedLocked();
    g_gyro_cached = state;
    scheduleGyroPrefsFlushLocked();
    pthread_mutex_unlock(&g_gyro_lock);
    return VPhoneGyroscopePublish(state, YES);
}

static void gyro_capture_baseline(VPMotionBaseline *baseline) {
    pthread_mutex_lock(&g_gyro_lock);
    ensureGyroLoadedLocked();
    VPhoneGyroscopeState state = g_gyro_cached;
    pthread_mutex_unlock(&g_gyro_lock);
    baseline->gyro_enabled = state.enabled ? true : false;
    baseline->gyro_x = state.x;
    baseline->gyro_y = state.y;
    baseline->gyro_z = state.z;
}

static void gyro_publish_transient(const VPMotionBaseline *baseline,
                                   double d_roll, double d_pitch, double d_yaw,
                                   double d_gx, double d_gy, double d_gz,
                                   double d_ax, double d_ay, double d_az) {
    (void)d_roll; (void)d_pitch; (void)d_yaw;
    (void)d_ax; (void)d_ay; (void)d_az;
    double bx = baseline->gyro_enabled ? baseline->gyro_x : 0.0;
    double by = baseline->gyro_enabled ? baseline->gyro_y : 0.0;
    double bz = baseline->gyro_enabled ? baseline->gyro_z : 0.0;
    VPhoneGyroscopeState transient = {
        YES,
        fmax(-1000.0, fmin(1000.0, bx + d_gx)),
        fmax(-1000.0, fmin(1000.0, by + d_gy)),
        fmax(-1000.0, fmin(1000.0, bz + d_gz)),
    };
    VPhoneGyroscopePublish(transient, YES);
}

static void gyro_restore_baseline(const VPMotionBaseline *baseline) {
    (void)baseline;
    pthread_mutex_lock(&g_gyro_lock);
    ensureGyroLoadedLocked();
    VPhoneGyroscopeState current = g_gyro_cached;
    pthread_mutex_unlock(&g_gyro_lock);
    VPhoneGyroscopePublish(current, YES);
}

// Re-seed notifyd after boot/daemon restart before any host editor is opened.
__attribute__((constructor)) static void VPhoneGyroscopeInitialize(void) {
    @autoreleasepool {
        vp_hid_register_gyro_hooks(gyro_capture_baseline, gyro_publish_transient, gyro_restore_baseline);
        pthread_mutex_lock(&g_gyro_lock);
        ensureGyroLoadedLocked();
        VPhoneGyroscopeState state = g_gyro_cached;
        pthread_mutex_unlock(&g_gyro_lock);
        VPhoneGyroscopePublish(state, YES);
    }
}
