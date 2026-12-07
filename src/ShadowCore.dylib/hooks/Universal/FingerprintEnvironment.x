#import "UniversalHooks.h"
#import "../../policy/FingerprintEnvironment.h"
#import "../../policy/FingerprintStorage.h"
#import <Shadow/FingerprintBattery.h>
#import <UIKit/UIKit.h>
#include <CommonCrypto/CommonHMAC.h>
#include <stdint.h>
#include <stdlib.h>
#include <dlfcn.h>
#include <execinfo.h>
#include <string.h>
#include <pthread.h>

static unsigned shdw_environment_scheduled;
static unsigned shdw_environment_requested;
static unsigned shdw_environment_brightness_state;
static CGFloat (*shdw_environment_native_brightness)(id, SEL);
static unsigned shdw_environment_batteryLevel_state;
static float (*shdw_environment_native_batteryLevel)(id, SEL);
static unsigned shdw_environment_batteryState_state;
static UIDeviceBatteryState (*shdw_environment_native_batteryState)(id, SEL);
static unsigned shdw_environment_isLowPowerModeEnabled_state;
static BOOL (*shdw_environment_native_isLowPowerModeEnabled)(id, SEL);
static unsigned shdw_environment_thermalState_state;
static NSProcessInfoThermalState (*shdw_environment_native_thermalState)(id, SEL);

static double shdw_environment_brightness_scale(void) {
    static double scale = 1.0;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SHADOW_INTERNAL_SCOPE {
            id seed = SHDWFingerprintData(NSBundle.mainBundle.bundleIdentifier)[@"InterfaceSeed"];
            if ([seed isKindOfClass:NSData.class] && [seed length] == 32) {
                static const char label[] = "shadow.brightness-curve.v1";
                unsigned char digest[32];
                CCHmac(kCCHmacAlgSHA256, [seed bytes], [seed length], label, sizeof(label) - 1, digest);
                uint32_t value = ((uint32_t)digest[0] << 24) | ((uint32_t)digest[1] << 16) |
                                 ((uint32_t)digest[2] << 8) | (uint32_t)digest[3];
                scale = 0.85 + ((double)value / UINT32_MAX) * 0.30;
            }
        }
    });
    return scale;
}

static double shdw_environment_battery_coefficient(void) {
    static double coefficient;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SHADOW_INTERNAL_SCOPE {
            coefficient = SHDWFingerprintBatteryCoefficientForData(
                SHDWFingerprintData(NSBundle.mainBundle.bundleIdentifier));
        }
    });
    return coefficient;
}

static float shdw_environment_battery_value(id device) {
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    static SHDWFingerprintBattery battery;
    double coefficient = shdw_environment_battery_coefficient();
    pthread_mutex_lock(&lock);
    float current = -1.0f;
    if(__atomic_load_n(&shdw_environment_batteryLevel_state, __ATOMIC_ACQUIRE) >= 2)
        current = shdw_environment_native_batteryLevel(device, @selector(batteryLevel));
    float value = SHDWFingerprintBatteryUpdate(&battery, coefficient, current);
    pthread_mutex_unlock(&lock);
    return value;
}

static void shdw_environment_battery_prepare(void) {
    static dispatch_once_t once;
    if(__atomic_load_n(&shdw_environment_batteryLevel_state, __ATOMIC_ACQUIRE) < 2) return;
    dispatch_once(&once, ^{
        UIDevice *device = [UIDevice currentDevice];
        [device setBatteryMonitoringEnabled:YES];
        (void)shdw_environment_battery_value(device);
    });
}

static BOOL shdw_environment_has_getter(Class cls, SEL selector, const char *type) {
    Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
    if(!method || method_getNumberOfArguments(method) != 2) return NO;
    char actual[8] = {0};
    method_getReturnType(method, actual, sizeof(actual));
    return actual[0] == type[0];
}

static CGFloat shdw_environment_brightness(id self, SEL selector) {
    const void *caller = __builtin_extract_return_addr(__builtin_return_address(0));
    CGFloat current = shdw_environment_native_brightness(self, selector);
    if (shdw_fingerprint_app_caller(caller))
        return (CGFloat)SHDWFingerprintBrightness(current, shdw_environment_brightness_scale());
    return current;
}

static float shdw_environment_batteryLevel(id self, SEL selector) {
    const void *caller = __builtin_extract_return_addr(__builtin_return_address(0));
    if(shdw_fingerprint_app_caller(caller)) return shdw_environment_battery_value(self);
    return shdw_environment_native_batteryLevel(self, selector);
}

static UIDeviceBatteryState shdw_environment_batteryState(id self, SEL selector) {
    return shdw_environment_native_batteryState(self, selector);
}

static BOOL shdw_environment_isLowPowerModeEnabled(id self, SEL selector) {
    const void *caller = __builtin_extract_return_addr(__builtin_return_address(0));
    if(shdw_fingerprint_app_caller(caller)) {
        float level = shdw_environment_battery_value([UIDevice currentDevice]);
        if(level >= 0.0f) return level < 0.30f;
    }
    return shdw_environment_native_isLowPowerModeEnabled(self, selector);
}

static NSProcessInfoThermalState shdw_environment_thermalState(id self, SEL selector) {
    const void *caller = __builtin_extract_return_addr(__builtin_return_address(0));
    if(shdw_fingerprint_app_caller(caller)) return NSProcessInfoThermalStateNominal;
    return shdw_environment_native_thermalState(self, selector);
}

static void shdw_environment_install(SHDWHookSession *hooks, Class cls, SEL selector, const char *type,
    IMP replacement, IMP *original, unsigned *state) {
    if(!shdw_environment_has_getter(cls, selector, type)) return;
    unsigned expected = 0;
    if(!__atomic_compare_exchange_n(state, &expected, 1, NO,
        __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return;
    BOOL installed = [hooks hookMessageInClass:cls withSelector:selector
        withReplacement:(void *)replacement outOldPtr:(void **)original];
    __atomic_store_n(state, installed ? 2 : (*original ? 3 : 0), __ATOMIC_RELEASE);
}

static void shdw_environment_install_ready(SHDWHookSession *hooks) {
    SHDWHookSession *previous = SHDWHookSessionSetCurrent(hooks);
    @try {
        Class screenClass = objc_getClass("UIScreen");
        Class deviceClass = objc_getClass("UIDevice");
        Class processClass = object_getClass(NSProcessInfo.processInfo);
        shdw_environment_install(hooks, screenClass, @selector(brightness), @encode(CGFloat),
            (IMP)shdw_environment_brightness, (IMP *)&shdw_environment_native_brightness,
            &shdw_environment_brightness_state);
        shdw_environment_install(hooks, deviceClass, @selector(batteryLevel), @encode(float),
            (IMP)shdw_environment_batteryLevel, (IMP *)&shdw_environment_native_batteryLevel,
            &shdw_environment_batteryLevel_state);
        shdw_environment_battery_prepare();
        shdw_environment_install(hooks, deviceClass, @selector(batteryState), @encode(UIDeviceBatteryState),
            (IMP)shdw_environment_batteryState, (IMP *)&shdw_environment_native_batteryState,
            &shdw_environment_batteryState_state);
        shdw_environment_install(hooks, processClass, @selector(isLowPowerModeEnabled), @encode(BOOL),
            (IMP)shdw_environment_isLowPowerModeEnabled, (IMP *)&shdw_environment_native_isLowPowerModeEnabled,
            &shdw_environment_isLowPowerModeEnabled_state);
        shdw_environment_install(hooks, processClass, @selector(thermalState), @encode(NSProcessInfoThermalState),
            (IMP)shdw_environment_thermalState, (IMP *)&shdw_environment_native_thermalState,
            &shdw_environment_thermalState_state);
    } @finally {
        SHDWHookSessionSetCurrent(previous);
    }
}

static BOOL shdw_environment_is_complete(void) {
    return __atomic_load_n(&shdw_environment_brightness_state, __ATOMIC_ACQUIRE) >= 2 &&
        __atomic_load_n(&shdw_environment_batteryLevel_state, __ATOMIC_ACQUIRE) >= 2 &&
        __atomic_load_n(&shdw_environment_batteryState_state, __ATOMIC_ACQUIRE) >= 2 &&
        __atomic_load_n(&shdw_environment_isLowPowerModeEnabled_state, __ATOMIC_ACQUIRE) >= 2 &&
        __atomic_load_n(&shdw_environment_thermalState_state, __ATOMIC_ACQUIRE) >= 2;
}

void shdw_universal_fingerprint_environment_prepare(SHDWHookSession *hooks) {
    if(!hooks || !shdw_fingerprint_is_enabled() || shdw_environment_is_complete()) return;
    __atomic_store_n(&shdw_environment_requested, 1, __ATOMIC_RELEASE);
    unsigned expected = 0;
    if(!__atomic_compare_exchange_n(&shdw_environment_scheduled, &expected, 1, NO,
        __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        __atomic_store_n(&shdw_environment_requested, 0, __ATOMIC_RELEASE);
        @try {
            if(shdw_fingerprint_is_enabled()) shdw_environment_install_ready(hooks);
        } @finally {
            __atomic_store_n(&shdw_environment_scheduled, 0, __ATOMIC_RELEASE);
            if(__atomic_load_n(&shdw_environment_requested, __ATOMIC_ACQUIRE))
                shdw_universal_fingerprint_environment_prepare(hooks);
        }
    });
}

static BOOL shdw_environment_application_started(void) {
    static BOOL ready;
    if(ready) return YES;
    void *frames[64];
    int count = backtrace(frames, 64);
    for(int i = 0; i < count; i++) {
        Dl_info info = {0};
        if(dladdr(frames[i], &info) && info.dli_sname && info.dli_fname &&
           !strcmp(info.dli_sname, "UIApplicationMain") &&
           !strncmp(info.dli_fname, "/System/Library/", 16)) {
            ready = YES;
            return YES;
        }
    }
    return NO;
}

void shdw_universal_fingerprint_environment_dlopen_completed(SHDWHookSession *hooks) {
    if(!hooks || !shdw_fingerprint_is_enabled() || shdw_environment_is_complete()) return;
    if(!NSThread.isMainThread || !shdw_environment_application_started()) {
        shdw_universal_fingerprint_environment_prepare(hooks);
        return;
    }
    shdw_environment_install_ready(hooks);
}
