#import "../../SHDWHookSession.h"
#import <Shadow/Core.h>
#import "../../policy/FingerprintGPSProjection.h"
#import "../../policy/FingerprintStorage.h"
#import <Shadow/FingerprintGPS.h>
#import <Shadow/FingerprintConfiguration.h>
#include <errno.h>

static CLLocationCoordinate2D shdw_gps_coordinate = {NAN, NAN};
static double shdw_gps_altitude = NAN;
static NSString *shdw_photo_system_version;
static NSTimeZone *shdw_photo_target_zone;
static SHDWHookSession *shdw_gps_hooks;

static CLLocation *shdw_gps_location(CLLocation *location) {
    if([Shadow shdwIsInternalRead]) return location;
    SHADOW_INTERNAL_SCOPE {
        return SHDWGPSProjectLocation(location, shdw_gps_coordinate, shdw_gps_altitude);
    }
    return location;
}

static NSArray *shdw_gps_locations(NSArray *locations) {
    if(![locations isKindOfClass:NSArray.class] || [Shadow shdwIsInternalRead]) return locations;
    NSMutableArray *projected = nil;
    SHADOW_INTERNAL_SCOPE {
        for(NSUInteger index = 0; index < locations.count; index++) {
            CLLocation *original = locations[index];
            CLLocation *location = SHDWGPSProjectLocation(original, shdw_gps_coordinate, shdw_gps_altitude);
            if(location == original) continue;
            if(!projected) projected = [locations mutableCopy];
            projected[index] = location;
        }
    }
    return projected ? [projected copy] : locations;
}

static BOOL shdw_gps_method_matches(Method method, unsigned arguments, char returnType) {
    if(!method || method_getNumberOfArguments(method) != arguments) return NO;
    char type[8];
    method_getReturnType(method, type, sizeof(type));
    if(type[0] != returnType) return NO;
    for(unsigned index = 2; index < arguments; index++) {
        method_getArgumentType(method, index, type, sizeof(type));
        if(type[0] != '@') return NO;
    }
    return YES;
}

typedef struct {
    IMP original;
    SEL selector;
} SHDWGPSDelegateHook;

static IMP shdw_gps_delegate_implementation(SHDWGPSDelegateHook *hook, unsigned arguments) {
    if(arguments == 4) {
        return imp_implementationWithBlock(^(id delegate, CLLocationManager *manager, NSArray *locations) {
            int nativeErrno = errno;
            if([manager isKindOfClass:CLLocationManager.class]) locations = shdw_gps_locations(locations);
            errno = nativeErrno;
            ((void (*)(id, SEL, id, id))hook->original)(delegate, hook->selector, manager, locations);
        });
    }
    return imp_implementationWithBlock(^(id delegate, CLLocationManager *manager, CLLocation *location, CLLocation *oldLocation) {
        int nativeErrno = errno;
        if([manager isKindOfClass:CLLocationManager.class]) {
            location = shdw_gps_location(location);
            oldLocation = shdw_gps_location(oldLocation);
        }
        errno = nativeErrno;
        ((void (*)(id, SEL, id, id, id))hook->original)(delegate, hook->selector, manager, location, oldLocation);
    });
}

static void shdw_gps_prepare_delegate(id delegate) {
    if(!delegate || [Shadow shdwIsInternalRead]) return;
    static NSMutableDictionary<NSValue *, NSMutableSet<NSString *> *> *attempted;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ attempted = [NSMutableDictionary new]; });
    const struct { SEL selector; unsigned arguments; } callbacks[] = {
        { @selector(locationManager:didUpdateLocations:), 4 },
        { @selector(locationManager:didUpdateToLocation:fromLocation:), 5 },
    };

    SHADOW_INTERNAL_SCOPE {
        @synchronized(attempted) {
            for(Class cls = object_getClass(delegate); cls && cls != NSObject.class; cls = class_getSuperclass(cls)) {
                NSValue *key = [NSValue valueWithPointer:(__bridge const void *)cls];
                NSMutableSet<NSString *> *selectors = attempted[key];
                for(unsigned index = 0; index < sizeof(callbacks) / sizeof(*callbacks); index++) {
                    SEL selector = callbacks[index].selector;
                    Method method = class_getInstanceMethod(cls, selector);
                    if(method == class_getInstanceMethod(class_getSuperclass(cls), selector) ||
                       !shdw_gps_method_matches(method, callbacks[index].arguments, 'v')) continue;
                    NSString *name = NSStringFromSelector(selector);
                    if([selectors containsObject:name]) continue;

                    SHDWGPSDelegateHook *hook = calloc(1, sizeof(*hook));
                    if(!hook) continue;
                    hook->selector = selector;
                    IMP replacement = shdw_gps_delegate_implementation(hook, callbacks[index].arguments);
                    if(!replacement) {
                        free(hook);
                        continue;
                    }
                    if(!selectors) attempted[key] = selectors = [NSMutableSet new];
                    [selectors addObject:name];
                    [shdw_gps_hooks hookMessageInClass:cls withSelector:selector withReplacement:(void *)replacement
                                            outOldPtr:(void **)&hook->original];
                }
            }
        }
    }
}

static void (*shdw_native_gps_set_delegate)(id, SEL, id);
static void shdw_gps_set_delegate(id manager, SEL selector, id delegate) {
    int nativeErrno = errno;
    shdw_gps_prepare_delegate(delegate);
    errno = nativeErrno;
    shdw_native_gps_set_delegate(manager, selector, delegate);
}

static CLLocation *(*shdw_native_gps_manager_location)(id, SEL);
static CLLocation *shdw_gps_manager_location(id manager, SEL selector) {
    CLLocation *location = shdw_native_gps_manager_location(manager, selector);
    int nativeErrno = errno;
    CLLocation *projected = shdw_gps_location(location);
    errno = nativeErrno;
    return projected;
}

static CLLocation *(*shdw_native_gps_update_location)(id, SEL);
static CLLocation *shdw_gps_update_location(id update, SEL selector) {
    CLLocation *location = shdw_native_gps_update_location(update, selector);
    int nativeErrno = errno;
    CLLocation *projected = shdw_gps_location(location);
    errno = nativeErrno;
    return projected;
}

static NSData *(*shdw_native_gps_photo_data)(id, SEL);
static NSData *shdw_gps_photo_data(id photo, SEL selector) {
    NSData *data = shdw_native_gps_photo_data(photo, selector);
    int nativeErrno = errno;
    if(![Shadow shdwIsInternalRead]) {
        SHADOW_INTERNAL_SCOPE {
            data = SHDWFingerprintProjectPhotoWithTimeZone(data, shdw_gps_coordinate, shdw_gps_altitude,
                shdw_photo_system_version, NSTimeZone.systemTimeZone, shdw_photo_target_zone);
        }
    }
    errno = nativeErrno;
    return data;
}

static void shdw_gps_hook_getter(SHDWHookSession *hooks, const char *className, SEL selector,
                                void *replacement, void **original) {
    [hooks performWhenTargetAvailable:^BOOL(SHDWHookSession *session) {
        Class cls = objc_getClass(className);
        Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
        if(!method) return NO;
        if(shdw_gps_method_matches(method, 2, '@')) {
            [session hookMessageInClass:cls withSelector:selector withReplacement:replacement outOldPtr:original];
        }
        return YES;
    }];
}

void shdw_universal_fingerprint_gps(SHDWHookSession *hooks, NSString *bundleID) {
    BOOL wantsGPS = NO;
    SHADOW_INTERNAL_SCOPE {
        NSDictionary *configuration = SHDWFingerprintConfig(bundleID);
        NSDictionary *localization = [SHDWFingerprintConfiguration resolvedLocalizationForConfiguration:configuration];
        if(localization) {
            shdw_photo_target_zone = [NSTimeZone timeZoneWithName:localization[@"TimeZone"]];
        }
        id gps = SHDWFingerprintData(bundleID)[@"GPS"];
        wantsGPS = SHDWGPSConfigEnabled(configuration) && [gps isKindOfClass:NSDictionary.class] &&
            SHDWGPSCoordinatesValid(gps[@"Latitude"], gps[@"Longitude"]);
        if([configuration[@"System"][@"Mode"] isEqual:@"profile"]) {
            id version = SHDWFingerprintSystem(bundleID)[@"Version"];
            if([version isKindOfClass:NSString.class] && [version length]) shdw_photo_system_version = [version copy];
        }
    }
    if(shdw_photo_system_version.length || shdw_photo_target_zone || wantsGPS)
        shdw_gps_hook_getter(hooks, "AVCapturePhoto", sel_registerName("fileDataRepresentation"),
            (void *)shdw_gps_photo_data, (void **)&shdw_native_gps_photo_data);
    SHADOW_INTERNAL_SCOPE {
        id config = SHDWFingerprintConfig(bundleID)[@"GPS"];
        id enabled = [config isKindOfClass:NSDictionary.class] ? config[@"Enabled"] : nil;
        if(![enabled isKindOfClass:NSNumber.class] || ![enabled boolValue]) return;

        id data = SHDWFingerprintData(bundleID)[@"GPS"];
        if(![data isKindOfClass:NSDictionary.class]) return;
        id latitude = data[@"Latitude"];
        id longitude = data[@"Longitude"];
        if(!SHDWGPSCoordinatesValid(latitude, longitude)) return;
        shdw_gps_altitude = SHDWGPSAltitudeValid(data[@"Altitude"]) ? [data[@"Altitude"] doubleValue] : NAN;
        shdw_gps_coordinate = CLLocationCoordinate2DMake([latitude doubleValue], [longitude doubleValue]);
    }

    shdw_gps_hooks = hooks;
    Class manager = CLLocationManager.class;
    if(shdw_gps_method_matches(class_getInstanceMethod(manager, @selector(setDelegate:)), 3, 'v')) {
        [hooks hookMessageInClass:manager withSelector:@selector(setDelegate:) withReplacement:(void *)shdw_gps_set_delegate
                      outOldPtr:(void **)&shdw_native_gps_set_delegate];
    }
    shdw_gps_hook_getter(hooks, "CLLocationManager", @selector(location),
        (void *)shdw_gps_manager_location, (void **)&shdw_native_gps_manager_location);
    if(@available(iOS 17.0, *)) {
        shdw_gps_hook_getter(hooks, "CLUpdate", @selector(location),
            (void *)shdw_gps_update_location, (void **)&shdw_native_gps_update_location);
    }
}
