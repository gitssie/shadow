@protocol OTAFollowUpItem <NSObject>
- (NSString *)clientIdentifier;
- (NSString *)uniqueIdentifier;
@end

@protocol OTAFollowUpController <NSObject>
- (instancetype)initWithClientIdentifier:(NSString *)client;
- (NSArray *)pendingFollowUpItems:(NSError **)error;
- (BOOL)clearPendingFollowUpItemsWithUniqueIdentifiers:(NSArray *)identifiers error:(NSError **)error;
@end

static NSString *const OTAClient = @"com.apple.SoftwareUpdateServices.followup";
static NSString *const OTAUpdateAvailable = @"com.apple.SoftwareUpdateServices.followup.updateAvailable";

static BOOL HasOTAUpdate(NSArray *items) {
    for (id<OTAFollowUpItem> item in items) {
        if ([[item clientIdentifier] isEqual:OTAClient] && [[item uniqueIdentifier] isEqual:OTAUpdateAvailable])
            return YES;
    }
    return NO;
}

static BOOL ClearOTAUpdate(id<OTAFollowUpController> controller) {
    NSError *error = nil;
    NSArray *items = [controller pendingFollowUpItems:&error];
    if (error || ![items isKindOfClass:NSArray.class]) return NO;
    if (!HasOTAUpdate(items)) return YES;
    if (![controller clearPendingFollowUpItemsWithUniqueIdentifiers:@[OTAUpdateAvailable] error:&error] || error)
        return NO;
    items = [controller pendingFollowUpItems:&error];
    return !error && [items isKindOfClass:NSArray.class] && !HasOTAUpdate(items);
}

static BOOL DismissOTAUpdate(void) {
    @try {
        if (!dlopen("/System/Library/PrivateFrameworks/CoreFollowUp.framework/CoreFollowUp", RTLD_LAZY | RTLD_LOCAL))
            return NO;
        Class cls = NSClassFromString(@"FLFollowUpController");
        id<OTAFollowUpController> controller = [(id<OTAFollowUpController>)[cls alloc] initWithClientIdentifier:OTAClient];
        return ClearOTAUpdate(controller);
    } @catch (NSException *exception) {
        return NO;
    }
}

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
        return @{@"ok":@YES, @"restartRequired":@YES, @"otaReminderCleared":@(DismissOTAUpdate())};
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
