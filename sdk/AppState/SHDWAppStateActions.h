#pragma once
#import <Foundation/Foundation.h>

// Routing and error semantics for the existing state protocol. A client-visible
// operation still goes through the helper's request and ownership checks.
typedef NS_OPTIONS(NSUInteger, SHDWActionFlags) {
    SHDWActionManager = 1 << 0,
    SHDWActionExternal = 1 << 1,
    SHDWActionWrites = 1 << 2,
    SHDWActionMayPartiallyApply = 1 << 3,
    SHDWActionUsesInput = 1 << 4,
    SHDWActionExclusive = 1 << 5,
    SHDWActionSDKOnly = 1 << 6,
};

static inline SHDWActionFlags SHDWActionOptions(NSString *action) {
    static NSDictionary<NSString *, NSNumber *> *options;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const SHDWActionFlags edit = SHDWActionManager | SHDWActionWrites;
        const SHDWActionFlags reset = SHDWActionWrites | SHDWActionMayPartiallyApply;
        const SHDWActionFlags externalEdit = SHDWActionExternal | SHDWActionWrites;
        options = @{
            @"catalog":@(SHDWActionManager),
            @"queryCatalog":@(SHDWActionManager),
            @"recheck":@(SHDWActionManager),
            @"backup":@(edit),
            @"restore":@(SHDWActionManager | reset),
            @"backupAndReset":@(SHDWActionManager | reset),
            @"discardAndReset":@(SHDWActionSDKOnly | reset),
            @"edit":@(edit),
            @"editBusiness":@(edit),
            @"setDeleteLocked":@(edit),
            @"delete":@(edit),
            @"capabilities":@(SHDWActionExternal),
            @"externalActiveFingerprint":@(SHDWActionExternal),
            @"externalBackupOverview":@(SHDWActionExternal),
            @"externalCatalog":@(SHDWActionExternal),
            @"externalQueryCatalog":@(SHDWActionExternal),
            @"externalBackupDetail":@(SHDWActionExternal),
            @"externalOwnership":@(SHDWActionExternal),
            @"externalVerify":@(SHDWActionExternal),
            @"exportState":@(SHDWActionExternal),
            @"externalClaim":@(externalEdit),
            @"externalRelease":@(externalEdit),
            @"externalEdit":@(externalEdit),
            @"externalDelete":@(externalEdit),
            @"importState":@(externalEdit | SHDWActionUsesInput),
            @"cookieGet":@(SHDWActionExternal | SHDWActionUsesInput | SHDWActionExclusive),
            @"cookieSet":@(externalEdit | SHDWActionUsesInput),
        };
    });
    return action ? (SHDWActionFlags)options[action].unsignedIntegerValue : 0;
}

static inline BOOL SHDWStateBoolean(id value) {
    return value && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
}

// Older callers used boxed integers for saveCurrent. Keep that exception local.
static inline BOOL SHDWValidSaveCurrent(id value) {
    return SHDWStateBoolean(value) ||
           ([value isKindOfClass:NSNumber.class] && ([value isEqual:@0] || [value isEqual:@1]));
}
