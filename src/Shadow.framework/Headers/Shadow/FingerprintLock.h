#ifndef shadow_fingerprint_lock_h
#define shadow_fingerprint_lock_h

#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>

typedef NS_ENUM(NSUInteger, SHDWFingerprintLockOperation) {
    SHDWFingerprintLockOperationRefresh,
    SHDWFingerprintLockOperationConfiguration,
    SHDWFingerprintLockOperationGPSEnabled,
    SHDWFingerprintLockOperationRemove,
    SHDWFingerprintLockOperationRefreshGPS,
};

// Code-owned exceptions; these never change the saved lock state.
static inline NSSet<NSNumber *> *SHDWFingerprintBypassLockConfig(void) {
    static NSSet<NSNumber *> *bypassLockConfig;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bypassLockConfig = [NSSet setWithArray:@[
            @(SHDWFingerprintLockOperationGPSEnabled),
            @(SHDWFingerprintLockOperationRefreshGPS),
        ]];
    });
    return bypassLockConfig;
}

static inline BOOL SHDWFingerprintLockAllows(BOOL locked, SHDWFingerprintLockOperation operation) {
    return !locked || [SHDWFingerprintBypassLockConfig() containsObject:@(operation)];
}

#endif
