#import "Include/VphonedNative.h"

#include <dlfcn.h>
#include <stdint.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

// backboardd routes the digitizer events vphoned injects (vphoned_touch.m)
// through the guest's main touchscreen, and drops them as missing-digitizer
// when there is none. No guest under vphone-hv has one: the session's virtio
// input device is driven by AppleVirtIOInput, which knows keyboards, mice and
// trackpads and publishes this one as a mouse (Generic Desktop page, usage 2),
// and there is no USB touchscreen as in 2.x. iOS 16.6 (20G81)
// lacked it for another reason: Virtualization.framework's touchscreen needs a
// DriverKit driver that cannot start on that base. Registering a HID
// touchscreen gives the unchanged touch, edge and multi-finger injection a
// native route. No reports are synthesized; the device exists for vphoned's
// lifetime.
static CFTypeRef gTouchscreen;
static const uint8_t touchscreenDescriptor[] = {
    0x05, 0x0d, 0x09, 0x04, 0xa1, 0x01, 0x85, 0x01, // Touchscreen, report 1.
    0x09, 0x22, 0xa1, 0x02,                         // Finger.
    0x09, 0x42, 0x09, 0x32, 0x15, 0x00, 0x25, 0x01,
    0x75, 0x01, 0x95, 0x02, 0x81, 0x02,             // Tip switch and range.
    0x75, 0x06, 0x95, 0x01, 0x81, 0x03,             // Padding.
    0x09, 0x51, 0x15, 0x00, 0x25, 0x7f,
    0x75, 0x08, 0x95, 0x01, 0x81, 0x02,             // Contact identifier.
    0x05, 0x01, 0x09, 0x30, 0x09, 0x31,
    0x15, 0x00, 0x26, 0xff, 0x7f,
    0x75, 0x10, 0x95, 0x02, 0x81, 0x02, 0xc0,       // Absolute X and Y.
    0x05, 0x0d, 0x09, 0x54, 0x15, 0x00, 0x25, 0x01,
    0x75, 0x08, 0x95, 0x01, 0x81, 0x02, 0xc0,       // Contact count.
};

static uint64_t fnv1a_mix(uint64_t hash, const void *bytes, size_t length) {
    const uint8_t *p = (const uint8_t *)bytes;
    for (size_t i = 0; i < length; i++) {
        hash ^= (uint64_t)p[i];
        hash *= 0x100000001b3ULL;
    }
    return hash;
}

/// Derive a stable, hardware-like embedded multitouch module serial from device
/// tree identity (unique-chip-id / chip-id) or hw.model instead of exposing PID.
static NSString *default_touchscreen_serial(void *ioKit) {
    uint64_t hash = 0xcbf29ce484222325ULL;
    bool seeded = false;

    if (ioKit) {
        typedef uint32_t vp_io_entry_t;
        vp_io_entry_t (*entryFromPath)(uint32_t, const char *) = dlsym(ioKit, "IORegistryEntryFromPath");
        CFTypeRef (*createProp)(vp_io_entry_t, CFStringRef, CFAllocatorRef, uint32_t) =
            dlsym(ioKit, "IORegistryEntryCreateCFProperty");
        int (*releaseObj)(vp_io_entry_t) = dlsym(ioKit, "IOObjectRelease");
        if (entryFromPath && createProp && releaseObj) {
            vp_io_entry_t chosen = entryFromPath(0, "IODeviceTree:/chosen");
            if (chosen) {
                CFStringRef keys[2] = {CFSTR("unique-chip-id"), CFSTR("chip-id")};
                for (size_t i = 0; i < 2; i++) {
                    CFTypeRef val = createProp(chosen, keys[i], kCFAllocatorDefault, 0);
                    if (val) {
                        if (CFGetTypeID(val) == CFDataGetTypeID()) {
                            CFIndex len = CFDataGetLength((CFDataRef)val);
                            if (len > 0) {
                                hash = fnv1a_mix(hash, CFDataGetBytePtr((CFDataRef)val), (size_t)len);
                                seeded = true;
                            }
                        }
                        CFRelease(val);
                    }
                }
                releaseObj(chosen);
            }
        }
    }

    if (!seeded) {
        char model[128] = {0};
        size_t len = sizeof(model) - 1;
        if (sysctlbyname("hw.model", model, &len, NULL, 0) == 0 && model[0]) {
            hash = fnv1a_mix(hash, model, strlen(model));
        }
        static const char salt[] = "AppleEmbeddedMultitouchSPI";
        hash = fnv1a_mix(hash, salt, sizeof(salt) - 1);
    }

    uint64_t suffix = hash & 0xffffffffffffULL;
    return [NSString stringWithFormat:@"MT%012llX", (unsigned long long)suffix];
}

NSDictionary<NSString *, id> *vp_touchscreen_properties(NSString * _Nullable serial) {
    NSString *resolvedSerial = (serial && serial.length > 0) ? serial : default_touchscreen_serial(NULL);
    return @{
        @"ReportDescriptor": [NSData dataWithBytes:touchscreenDescriptor length:sizeof(touchscreenDescriptor)],
        @"VendorID": @0x05ac,
        @"ProductID": @0x0322,
        @"VersionNumber": @0x0100,
        @"Manufacturer": @"Apple Inc.",
        @"Product": @"Apple Embedded Multitouch",
        @"SerialNumber": resolvedSerial,
        @"Transport": @"SPI",
        @"PrimaryUsagePage": @13,
        @"PrimaryUsage": @4,
        @"Built-In": @YES,
        @"DisplayIntegrated": @YES,
    };
}

/// Registers the touchscreen unless the guest already has one (Digitizer
/// page 13, usage 4), once per vphoned.
static void register_touchscreen_once(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *ioKit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
        void *(*createDevice)(CFAllocatorRef, CFDictionaryRef) = ioKit ? dlsym(ioKit, "IOHIDUserDeviceCreate") : NULL;
        void *(*createClient)(CFAllocatorRef) = ioKit ? dlsym(ioKit, "IOHIDEventSystemClientCreate") : NULL;
        CFArrayRef (*copyServices)(const void *) = ioKit ? dlsym(ioKit, "IOHIDEventSystemClientCopyServices") : NULL;
        CFTypeRef (*copyProperty)(const void *, CFStringRef) = ioKit ? dlsym(ioKit, "IOHIDServiceClientCopyProperty") : NULL;
        if (!createDevice || !createClient || !copyServices || !copyProperty) return;
        void *client = createClient(kCFAllocatorDefault);
        if (!client) return;
        CFArrayRef services = copyServices(client);
        BOOL alreadyPresent = NO;
        for (CFIndex index = 0; services && index < CFArrayGetCount(services); index++) {
            const void *service = CFArrayGetValueAtIndex(services, index);
            NSNumber *page = CFBridgingRelease(copyProperty(service, CFSTR("PrimaryUsagePage")));
            NSNumber *usage = CFBridgingRelease(copyProperty(service, CFSTR("PrimaryUsage")));
            if ([page isKindOfClass:NSNumber.class] && [usage isKindOfClass:NSNumber.class] &&
                page.unsignedIntValue == 13 && usage.unsignedIntValue == 4) alreadyPresent = YES;
        }
        if (services) CFRelease(services);
        CFRelease(client);
        if (alreadyPresent) return;
        NSDictionary *properties = vp_touchscreen_properties(default_touchscreen_serial(ioKit));
        gTouchscreen = createDevice(kCFAllocatorDefault, (__bridge CFDictionaryRef)properties);
        NSLog(@"vphoned: built-in touchscreen %@", gTouchscreen ? @"registered" : @"unavailable");
    });
}

void vp_touchscreen_start(void) {
    // Which guests get one is `GuestRuntimePlatform.registersTouchscreen`: the
    // tvOS agent also runs on HomeView, which has one, unlike Apple TV and HomePod.
    register_touchscreen_once();
}

void vp_ios16_touchscreen_start(void) {
    NSOperatingSystemVersion version = NSProcessInfo.processInfo.operatingSystemVersion;
    if (version.majorVersion != 16 || version.minorVersion != 6 ||
        access("/usr/lib/vphone-ios16-touchscreen", F_OK) != 0) return;
    register_touchscreen_once();
}
