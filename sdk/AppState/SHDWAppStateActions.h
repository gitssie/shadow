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
    SHDWActionAdvertised = 1 << 7,
    SHDWActionMetadataQuery = 1 << 8,
};

static inline NSDictionary<NSString *, NSNumber *> *SHDWActionDefinitions(void) {
    static NSDictionary<NSString *, NSNumber *> *options;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const SHDWActionFlags edit = SHDWActionManager | SHDWActionWrites;
        const SHDWActionFlags reset = SHDWActionWrites | SHDWActionMayPartiallyApply;
        const SHDWActionFlags externalRead = SHDWActionExternal | SHDWActionAdvertised;
        const SHDWActionFlags externalEdit = externalRead | SHDWActionWrites;
        options = @{
            @"queryCatalog":@(SHDWActionManager | SHDWActionMetadataQuery),
            @"environmentState":@(SHDWActionManager | SHDWActionMetadataQuery),
            @"recheck":@(SHDWActionManager),
            @"backup":@(edit | SHDWActionAdvertised),
            @"restore":@(SHDWActionManager | reset | SHDWActionAdvertised),
            @"backupAndReset":@(SHDWActionManager | reset | SHDWActionAdvertised),
            @"discardAndReset":@(SHDWActionSDKOnly | reset | SHDWActionAdvertised),
            @"edit":@(edit),
            @"editBusiness":@(edit),
            @"setDeleteLocked":@(edit),
            @"delete":@(edit),
            @"capabilities":@(SHDWActionExternal),
            @"externalActiveFingerprint":@(externalRead),
            @"externalBackupOverview":@(externalRead | SHDWActionMetadataQuery),
            @"externalQueryCatalog":@(externalRead | SHDWActionMetadataQuery),
            @"externalEnvironmentState":@(externalRead | SHDWActionMetadataQuery),
            @"externalBackupDetail":@(externalRead),
            @"externalOwnership":@(externalRead),
            @"externalVerify":@(externalRead),
            @"exportState":@(externalRead),
            @"externalClaim":@(externalEdit),
            @"externalRelease":@(externalEdit),
            @"externalEdit":@(externalEdit),
            @"externalDelete":@(externalEdit),
            @"importState":@(externalEdit | SHDWActionUsesInput),
            @"cookieGet":@(externalRead | SHDWActionUsesInput | SHDWActionExclusive),
            @"cookieSet":@(externalEdit | SHDWActionUsesInput),
        };
    });
    return options;
}

static inline SHDWActionFlags SHDWActionOptions(NSString *action) {
    return action ? (SHDWActionFlags)SHDWActionDefinitions()[action].unsignedIntegerValue : 0;
}

static inline NSArray<NSString *> *SHDWAdvertisedActions(void) {
    NSMutableArray *names = [NSMutableArray new];
    for (NSString *name in SHDWActionDefinitions())
        if (SHDWActionOptions(name) & SHDWActionAdvertised) [names addObject:name];
    return [names sortedArrayUsingSelector:@selector(compare:)];
}

static inline BOOL SHDWValidEnvironmentRequest(NSDictionary *request) {
    if (![request isKindOfClass:NSDictionary.class]) return NO;
    if (!request.count) return YES;
    NSString *identifier = request[@"idfv"];
    return request.count == 1 && [identifier isKindOfClass:NSString.class] &&
           identifier.length == 36 && [[NSUUID alloc] initWithUUIDString:identifier] != nil;
}

static inline BOOL SHDWSaveCurrentOrDefault(NSDictionary *request) {
    return request[@"saveCurrent"] ? [request[@"saveCurrent"] boolValue] : YES;
}

static inline BOOL SHDWStateBoolean(id value) {
    return value && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
}
