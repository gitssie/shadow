// Shared system domains keep these application records under a dictionary key.
static BOOL StateSystemPreferenceSetting(void) {
    Require(CFPreferencesSynchronize(CFSTR(SHADOW_PREFS_PLIST), CFSTR("mobile"), kCFPreferencesAnyHost), @"Cannot synchronize backup settings");
    id value = CFBridgingRelease(CFPreferencesCopyValue((__bridge CFStringRef)SHDW_SYSTEM_PREFERENCES_KEY, CFSTR(SHADOW_PREFS_PLIST), CFSTR("mobile"), kCFPreferencesAnyHost));
    return value ? [value boolValue] : YES;
}
static void StateApplySystemPreferenceSetting(NSDictionary *manifest) {
    id value = manifest[@"systemPreferencesEnabled"];
    Require([value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID(), @"Invalid scoped worker backup settings");
    systemPreferencesEnabledForOperation = [value boolValue];
}
static NSArray *StateSystemPreferenceScopes(void) {
    return @[
        @{@"domain":@"com.apple.corespotlightui", @"key":@"CSReceiverBundleIdentifierState"},
        @{@"domain":@"com.apple.metrickitd", @"key":@"MXClientDataRetrieved"},
        @{@"domain":@"com.apple.mt", @"key":@"KeepAppsUpToDateAppList"},
        @{@"domain":@"com.apple.mt.lastLaunch", @"key":@"launches"},
        @{@"domain":@"com.apple.osanalytics.addaily", @"key":@"netUsageBaseline"}
    ];
}
static void StateValidateSystemPreferences(id records, NSDictionary *target) {
    Require([records isKindOfClass:NSArray.class], @"Invalid archived system preferences");
    NSMutableSet *seen = [NSMutableSet new];
    for (NSDictionary *record in records) {
        Require([record isKindOfClass:NSDictionary.class] && record.count == 4 &&
            [StateSystemPreferenceScopes() containsObject:@{@"domain":record[@"domain"] ?: @"", @"key":record[@"key"] ?: @""}] &&
            [target[@"identifiers"] containsObject:record[@"identifier"] ?: NSNull.null] &&
            record[@"value"] &&
            [NSPropertyListSerialization propertyList:@[record[@"value"]] isValidForFormat:NSPropertyListBinaryFormat_v1_0], @"Archived system preferences are outside the application scope");
        NSArray *identity = @[record[@"domain"], record[@"key"], record[@"identifier"]];
        Require(![seen containsObject:identity], @"Duplicate archived system preference");
        [seen addObject:identity];
    }
}
static NSDictionary *StateSystemPreferenceRead(NSDictionary *scope) {
    NSDictionary *values = StatePreferenceRead(@{@"domain":scope[@"domain"], @"container":@"", @"host":@"any"}, @{});
    id entries = values[scope[@"key"]];
    Require(!entries || [entries isKindOfClass:NSDictionary.class], @"Unsupported system preference layout");
    return entries ?: @{};
}
static NSArray *StateCaptureSystemPreferences(NSDictionary *target) {
    if (!systemPreferencesEnabledForOperation) return @[];
    NSMutableArray *records = [NSMutableArray new];
    NSArray *identifiers = [target[@"identifiers"] sortedArrayUsingSelector:@selector(compare:)];
    for (NSDictionary *scope in StateSystemPreferenceScopes()) {
        NSDictionary *entries = StateSystemPreferenceRead(scope);
        for (NSString *identifier in identifiers) if (entries[identifier])
            [records addObject:@{@"domain":scope[@"domain"], @"key":scope[@"key"],
                @"identifier":identifier, @"value":entries[identifier]}];
    }
    return records;
}
static void StateRestoreSystemPreferences(NSArray *records, NSDictionary *target) {
    if (!systemPreferencesEnabledForOperation) return;
    StateValidateSystemPreferences(records, target);
    StatePreferencesSetAPI set = dlsym(RTLD_DEFAULT, "_CFPreferencesSetValueWithContainer");
    StatePreferencesSyncAPI sync = dlsym(RTLD_DEFAULT, "_CFPreferencesSynchronizeWithContainer");
    Require(set && sync, @"Native system preference import APIs unavailable");
    // Validate all current layouts before the first write.
    StateCaptureSystemPreferences(target);
    for (NSDictionary *scope in StateSystemPreferenceScopes()) {
        NSDictionary *current = StateSystemPreferenceRead(scope);
        NSMutableDictionary *desired = [current mutableCopy];
        [desired removeObjectsForKeys:target[@"identifiers"]];
        for (NSDictionary *record in records)
            if ([record[@"domain"] isEqual:scope[@"domain"]] && [record[@"key"] isEqual:scope[@"key"]])
                desired[record[@"identifier"]] = record[@"value"];
        if ([current isEqual:desired]) continue;
        set((__bridge CFStringRef)scope[@"key"], (__bridge CFPropertyListRef)desired,
            (__bridge CFStringRef)scope[@"domain"], CFSTR("mobile"), kCFPreferencesAnyHost, CFSTR("kCFPreferencesNoContainer"));
        Require(sync((__bridge CFStringRef)scope[@"domain"], CFSTR("mobile"), kCFPreferencesAnyHost, CFSTR("kCFPreferencesNoContainer")), @"Cannot synchronize system preferences");
        NSDictionary *readback = StateSystemPreferenceRead(scope);
        for (NSString *identifier in target[@"identifiers"])
            Require(readback[identifier] == desired[identifier] || [readback[identifier] isEqual:desired[identifier]], @"System preferences failed readback");
        if ([scope[@"domain"] isEqual:@"com.apple.mt"])
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("kKeepAppsUpToDateEnabledChangedNotification"), NULL, NULL, true);
    }
}



