#import "UniversalHooks.h"
#import "../../policy/FingerprintStorage.h"
#import <Shadow/FingerprintAdvertising.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>

static NSString *shdw_notifications_bundle;
static unsigned shdw_notifications_registered;
static NSString *const shdw_notifications_key = @"me.jjolano.shadow.advertisingAuthorization";

static NSInteger shdw_notifications_status(NSDictionary *profile) {
    id version = profile[@"ATTVersion"];
    NSString *environment = profile[@"AdvertisingIdentifier"];
    if (![version isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)version) == CFBooleanGetTypeID() ||
        ![version isEqual:@2] || !SHDWFingerprintAdvertisingUUIDValid(environment)) return 1;
    id saved = [NSUserDefaults.standardUserDefaults objectForKey:shdw_notifications_key];
    if (![saved isKindOfClass:NSDictionary.class] || ![saved[@"environment"] isEqual:environment]) return 0;
    id status = saved[@"notificationStatus"];
    return [status isKindOfClass:NSNumber.class] &&
        CFGetTypeID((__bridge CFTypeRef)status) != CFBooleanGetTypeID() && [status isEqual:@1] ? 1 : 0;
}

static BOOL shdw_notifications_override(void) {
    return shdw_fingerprint_is_enabled() && ![Shadow shdwIsInternalRead];
}

static NSInteger (*shdw_notifications_original_status)(id, SEL);
static NSInteger shdw_notifications_authorization(id self, SEL selector) {
    int saved = errno;
    if (!shdw_notifications_override()) {
        errno = saved;
        return shdw_notifications_original_status(self, selector);
    }
    NSInteger status;
    SHADOW_INTERNAL_SCOPE { status = shdw_notifications_status(SHDWFingerprintData(shdw_notifications_bundle)); }
    errno = saved;
    return status;
}

static void (*shdw_notifications_original_request)(id, SEL, NSUInteger, void (^)(BOOL, NSError *));
static void shdw_notifications_request(id self, SEL selector, NSUInteger options, void (^completion)(BOOL, NSError *)) {
    int saved = errno;
    if (!shdw_notifications_override()) {
        errno = saved;
        shdw_notifications_original_request(self, selector, options, completion);
        return;
    }
    uint32_t delay = 300 + arc4random_uniform(301);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)delay * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        NSError *error = nil;
        SHADOW_INTERNAL_SCOPE {
            NSDictionary *profile = SHDWFingerprintData(shdw_notifications_bundle);
            if (shdw_notifications_status(profile) == 0) {
                NSString *environment = profile[@"AdvertisingIdentifier"];
                NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
                id previous = [defaults objectForKey:shdw_notifications_key];
                NSMutableDictionary *updated = [previous isKindOfClass:NSDictionary.class] &&
                    [previous[@"environment"] isEqual:environment] ? [previous mutableCopy] : [NSMutableDictionary new];
                updated[@"environment"] = environment;
                updated[@"notificationStatus"] = @1;
                [defaults setObject:updated forKey:shdw_notifications_key];
                if (![defaults synchronize]) {
                    if (previous) [defaults setObject:previous forKey:shdw_notifications_key];
                    else [defaults removeObjectForKey:shdw_notifications_key];
                    [defaults synchronize];
                    error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil];
                }
            }
        }
        if (completion) completion(NO, error);
    });
    errno = saved;
}

void shdw_universal_fingerprint_notifications(SHDWHookSession *hooks, NSString *bundleID) {
    if (!hooks || !bundleID.length || !shdw_fingerprint_is_enabled()) return;
    unsigned expected = 0;
    if (!__atomic_compare_exchange_n(&shdw_notifications_registered, &expected, 1, NO,
        __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return;
    shdw_notifications_bundle = [bundleID copy];
    [hooks performWhenTargetAvailable:^BOOL(SHDWHookSession *session) {
        Class cls = objc_getClass("UNNotificationSettings");
        SEL selector = sel_registerName("authorizationStatus");
        Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
        if (!method) return NO;
        char type[8] = {0};
        method_getReturnType(method, type, sizeof(type));
        if (method_getNumberOfArguments(method) == 2 && !strcmp(type, @encode(NSInteger)))
            [session hookMessageInClass:cls withSelector:selector withReplacement:shdw_notifications_authorization
                outOldPtr:(void **)&shdw_notifications_original_status];
        return YES;
    }];
    [hooks performWhenTargetAvailable:^BOOL(SHDWHookSession *session) {
        Class cls = objc_getClass("UNUserNotificationCenter");
        SEL selector = sel_registerName("requestAuthorizationWithOptions:completionHandler:");
        Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
        if (!method) return NO;
        char result[8] = {0}, options[8] = {0}, completion[8] = {0};
        method_getReturnType(method, result, sizeof(result));
        method_getArgumentType(method, 2, options, sizeof(options));
        method_getArgumentType(method, 3, completion, sizeof(completion));
        if (method_getNumberOfArguments(method) == 4 && result[0] == 'v' &&
            !strcmp(options, @encode(NSUInteger)) && !strcmp(completion, "@?"))
            [session hookMessageInClass:cls withSelector:selector withReplacement:shdw_notifications_request
                outOldPtr:(void **)&shdw_notifications_original_request];
        return YES;
    }];
}
