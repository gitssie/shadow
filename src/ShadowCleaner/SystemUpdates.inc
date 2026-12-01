static NSArray<NSString *> *OTAServiceLabels(void) {
    return @[@"com.apple.mobile.softwareupdated", @"com.apple.OTATaskingAgent",
             @"com.apple.softwareupdateservicesd", @"com.apple.mobile.NRDUpdated"];
}
static NSDictionary *DisableUpdates(NSString *kind) {
    if ([kind isEqual:@"ota"]) {
        Require(!setgid(0) && !setuid(0) && getuid() == 0 && geteuid() == 0,
                @"Cannot enter the system update context.");
        for (NSString *label in OTAServiceLabels()) {
            mutated = YES;
            NSDictionary *result = RunBounded(JBPath(@"/usr/bin/launchctl"), @[@"disable", [@"system/" stringByAppendingString:label]], 8);
            Require([result[@"status"] intValue] == 0, @"Unable to disable system updates.");
        }
        NSDictionary *saved = [NSDictionary dictionaryWithContentsOfFile:@"/var/db/com.apple.xpc.launchd/disabled.plist"];
        for (NSString *label in OTAServiceLabels())
            Require([saved[label] isEqual:@YES], @"Unable to verify system update settings.");
        return @{@"ok":@YES, @"restartRequired":@YES};
    }
    Require([kind isEqual:@"appstore"], @"Invalid update setting.");
    void *framework = dlopen("/System/Library/PrivateFrameworks/StoreServices.framework/StoreServices", RTLD_LAZY | RTLD_LOCAL);
    Require(framework != NULL, @"App Store update settings are unavailable.");
    @try {
        CFStringRef *key = dlsym(framework, "kSSUserDefaultsKeyAutoUpdatesEnabled");
        CFStringRef *domain = dlsym(framework, "kSSUserDefaultsIdentifier");
        Require(key && domain && *key && *domain, @"App Store update settings are unavailable.");
        Require(!setgroups(0, NULL) && !setgid(501) && !setuid(501) && getuid() == 501 && geteuid() == 501,
                @"Cannot enter the App Store preferences context.");
        mutated = YES;
        CFPreferencesSetAppValue(*key, kCFBooleanFalse, *domain);
        Require(CFPreferencesAppSynchronize(*domain), @"Unable to save App Store update settings.");
        id value = CFBridgingRelease(CFPreferencesCopyAppValue(*key, *domain));
        Require([value isEqual:@NO], @"Unable to verify App Store update settings.");
        return @{@"ok":@YES, @"restartRequired":@NO};
    } @finally { dlclose(framework); }
}
