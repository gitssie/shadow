typedef CFArrayRef (*StatePermissionCopyAPI)(CFStringRef);
typedef Boolean (*StatePermissionResetAPI)(CFStringRef, CFStringRef);
typedef Boolean (*StatePermissionSetAPI)(CFStringRef, CFStringRef, Boolean);
typedef void (*StatePermissionStatesAPI)(CFStringRef, NSArray **, NSArray **, NSArray **);

static void *StatePermissionSymbol(const char *name) {
    void *symbol = dlsym(RTLD_DEFAULT, name);
    if (!symbol) {
        void *handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_NOW | RTLD_GLOBAL);
        if (handle) symbol = dlsym(handle, name);
    }
    Require(symbol != NULL, @"Native application permission APIs unavailable");
    return symbol;
}
static NSArray *StatePermissionInformation(NSString *identifier) {
    StatePermissionCopyAPI copy = StatePermissionSymbol("TCCAccessCopyInformationForBundleId");
    id information = CFBridgingRelease(copy((__bridge CFStringRef)identifier));
    Require([information isKindOfClass:NSArray.class], @"Cannot read application permissions");
    return information;
}
static BOOL StatePermissionService(id service) {
    return [service isKindOfClass:NSString.class] && [service hasPrefix:@"kTCCService"] &&
        [service length] > [@"kTCCService" length] && ![service isEqual:@"kTCCServicePasteboard"] && ![service isEqual:@"kTCCServiceAll"];
}
static void StateValidatePermissions(id records, NSDictionary *target) {
    Require([records isKindOfClass:NSArray.class], @"Invalid archived application permissions");
    NSMutableSet *seen = [NSMutableSet new];
    for (NSDictionary *record in records) {
        Require([record isKindOfClass:NSDictionary.class] && record.count == 3 &&
            [target[@"identifiers"] containsObject:record[@"identifier"] ?: NSNull.null] &&
            StatePermissionService(record[@"service"]) && [record[@"granted"] isKindOfClass:NSNumber.class] &&
            CFGetTypeID((__bridge CFTypeRef)record[@"granted"]) == CFBooleanGetTypeID(), @"Archived permissions are outside the application scope");
        NSArray *identity = @[record[@"identifier"], record[@"service"]];
        Require(![seen containsObject:identity], @"Duplicate archived application permission");
        [seen addObject:identity];
    }
}
static BOOL StateLimitedPhotoPermission(NSString *identifier) {
    StatePermissionStatesAPI states = dlsym(RTLD_DEFAULT, "PSGetAuthorizationStatesForService");
    if (!states) {
        void *handle = dlopen("/System/Library/PrivateFrameworks/Preferences.framework/Preferences", RTLD_NOW | RTLD_GLOBAL);
        if (handle) states = dlsym(handle, "PSGetAuthorizationStatesForService");
    }
    Require(states != NULL, @"Cannot distinguish limited photo access");
    NSArray *allowed = nil, *limited = nil, *denied = nil;
    states(CFSTR("kTCCServicePhotos"), &allowed, &limited, &denied);
    Require([allowed isKindOfClass:NSArray.class] && [limited isKindOfClass:NSArray.class] && [denied isKindOfClass:NSArray.class] &&
        ([allowed containsObject:identifier] || [limited containsObject:identifier] || [denied containsObject:identifier]), @"Cannot read photo authorization state");
    return [limited containsObject:identifier];
}
static NSArray *StateCapturePermissions(NSDictionary *target) {
    if (!systemPreferencesEnabledForOperation) return @[];
    StatePermissionSymbol("TCCAccessResetForBundleId");
    StatePermissionSymbol("TCCAccessSetForBundleId");
    NSMutableArray *records = [NSMutableArray new];
    for (NSString *identifier in [target[@"identifiers"] sortedArrayUsingSelector:@selector(compare:)]) {
        NSArray *information = [StatePermissionInformation(identifier) sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"kTCCInfoService"] compare:b[@"kTCCInfoService"]];
        }];
        for (NSDictionary *record in information) {
            NSString *service = record[@"kTCCInfoService"];
            if (!StatePermissionService(service)) continue;
            Require([record[@"kTCCInfoGranted"] isKindOfClass:NSNumber.class] && !record[@"kTCCInfoExpiredAt"], @"Unsupported temporary application permission");
            BOOL granted = [record[@"kTCCInfoGranted"] boolValue];
            if ([service isEqual:@"kTCCServicePhotos"] && StateLimitedPhotoPermission(identifier)) granted = YES;
            [records addObject:@{@"identifier":identifier, @"service":service, @"granted":@(granted)}];
        }
    }
    StateValidatePermissions(records, target);
    return records;
}
static NSDictionary *StatePermissionMap(NSArray *records) {
    NSMutableDictionary *map = [NSMutableDictionary new];
    for (NSDictionary *record in records) map[@[record[@"identifier"], record[@"service"]]] = record[@"granted"];
    return map;
}
static void StateRestorePermissions(NSArray *records, NSDictionary *target, BOOL allowPasteboard) {
    if (!systemPreferencesEnabledForOperation) return;
    if (records) StateValidatePermissions(records, target);
    NSArray *current = StateCapturePermissions(target);
    StatePermissionSetAPI set = StatePermissionSymbol("TCCAccessSetForBundleId");
    StatePermissionResetAPI reset = StatePermissionSymbol("TCCAccessResetForBundleId");
    if (records) {
        NSDictionary *desired = StatePermissionMap(records);
        NSDictionary *existing = StatePermissionMap(current);
        // Reset only this app's services absent from the snapshot; never reset all services.
        for (NSDictionary *record in current) if (!desired[@[record[@"identifier"], record[@"service"]]])
            Require(reset((__bridge CFStringRef)record[@"service"], (__bridge CFStringRef)record[@"identifier"]), @"Cannot clear application permission");
        for (NSDictionary *record in records) {
            BOOL limited = [record[@"service"] isEqual:@"kTCCServicePhotos"] &&
                existing[@[record[@"identifier"], record[@"service"]]] && StateLimitedPhotoPermission(record[@"identifier"]);
            if ([existing[@[record[@"identifier"], record[@"service"]]] isEqual:record[@"granted"]] && !limited) continue;
            Require(set((__bridge CFStringRef)record[@"service"], (__bridge CFStringRef)record[@"identifier"], [record[@"granted"] boolValue]), @"Cannot restore application permission");
        }
        Require([StatePermissionMap(StateCapturePermissions(target)) isEqual:desired], @"Restored application permissions failed readback");
        for (NSDictionary *record in records) if ([record[@"service"] isEqual:@"kTCCServicePhotos"] && [record[@"granted"] boolValue])
            Require(!StateLimitedPhotoPermission(record[@"identifier"]), @"Photo access was not restored to full access");
    }
    if (allowPasteboard) for (NSString *identifier in target[@"identifiers"]) {
        BOOL allowed = NO;
        for (NSDictionary *record in StatePermissionInformation(identifier))
            if ([record[@"kTCCInfoService"] isEqual:@"kTCCServicePasteboard"]) allowed = [record[@"kTCCInfoGranted"] boolValue];
        if (allowed) continue;
        Require(set(CFSTR("kTCCServicePasteboard"), (__bridge CFStringRef)identifier, true), @"Cannot allow pasting for the application");
        for (NSDictionary *record in StatePermissionInformation(identifier))
            if ([record[@"kTCCInfoService"] isEqual:@"kTCCServicePasteboard"]) allowed = [record[@"kTCCInfoGranted"] boolValue];
        Require(allowed, @"Paste authorization failed readback");
    }
}
