#import "../AppState/State.h"
#import "../AppState/Catalog.h"
#import "../../sdk/AppState/SHDWAppStateCatalogQuery.h"
#import "../common.h"
#import <Shadow/Settings.h>
#import <Shadow/Fingerprint.h>
#import <Shadow/FingerprintGPS.h>
#import <Shadow/FingerprintState.h>
#import <Shadow/FingerprintConfiguration.h>
#include <math.h>
#import "StateKeychain.inc"
#import "StatePreferences.inc"
#import "DocumentsReset.inc"

static NSString *const StateStorage = @"/private/var/mobile/Library/ShadowBackups";
static pid_t stateInitiatingParent;
static void StateParent(void) { Require(stateInitiatingParent > 1 && getppid() == stateInitiatingParent, @"The application state caller exited; the operation was stopped"); }
static NSData *StateEncode(id value) {
    NSData *data = StatePayloadData(value);
    Require(data != nil, @"Application state response exceeds its size limit"); return data;
}
static id StateDecode(NSData *data) {
    Require(data && data.length <= StateFrameLimit, @"Application state request exceeds its size limit");
    id result = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL];
    Require(result != nil, @"Invalid application state request"); return result;
}
static void StateOutput(NSDictionary *value) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingSortedKeys error:NULL];
    Require(data != nil, @"Cannot encode application state progress");
    Require(fwrite(data.bytes, 1, data.length, stdout) == data.length && fputc('\n', stdout) != EOF && !fflush(stdout), @"Application state output channel closed");
}
static SHDWStateProgress StateProgressHandler(void (^output)(NSDictionary *)) {
    __block double last=0;__block NSString *lastPhase=nil,*lastStage=nil;
    const double start=MonotonicSeconds();
    return ^(NSDictionary *event) {
        StateParent();double now=MonotonicSeconds();NSString *phase=event[@"phase"]?:@"",*stage=event[@"stage"]?:@"";
        if([phase isEqual:lastPhase]&&[stage isEqual:lastStage]&&now-last<0.1)return;
        last=now;lastPhase=phase;lastStage=stage;NSMutableDictionary *progress=[NSMutableDictionary new];
        for(NSString *key in @[@"phase",@"stage",@"bytes",@"entries"])if(event[key])progress[key]=event[key];
        progress[@"elapsedMs"]=@((uint64_t)((now-start)*1000.0));
        output(@{@"event":@"progress",@"progress":progress});
    };
}
// Payload checks are pure. Only reading or writing mobile preferences needs a worker.
static void StateValidateFingerprint(NSDictionary *fingerprint, NSDictionary *target) {
    Require([fingerprint isKindOfClass:NSDictionary.class] && [fingerprint[@"data"] isKindOfClass:NSDictionary.class] &&
        [fingerprint[@"configuration"] isKindOfClass:NSDictionary.class] &&
        [NSPropertyListSerialization propertyList:@[fingerprint[@"data"], fingerprint[@"configuration"]] isValidForFormat:NSPropertyListBinaryFormat_v1_0], @"Archived fingerprint preferences cannot be imported");
    NSDictionary *profile = fingerprint[@"data"];
    if (profile[@"GPS"] || profile[@"GPSAnchor"] || SHDWGPSConfigEnabled(fingerprint[@"configuration"]))
        Require(SHDWGPSSampleMatchesAnchor(profile[@"GPS"], profile[@"GPSAnchor"]), @"Archived GPS fingerprint is invalid.");
    Require(!fingerprint[@"resetBaseline"] || SHDWFingerprintResetBaselineValid(fingerprint[@"resetBaseline"]), @"Archived directory reset baseline is invalid");
    if (fingerprint[@"resetBaseline"]) {
        NSMutableSet *identifiers = [NSMutableSet new];
        for (NSDictionary *container in target[@"containers"]) if (container[@"identifier"]) [identifiers addObject:container[@"identifier"]];
        for (NSString *identifier in fingerprint[@"resetBaseline"][@"Containers"])
            Require([identifiers containsObject:identifier], @"Archived Documents baseline is outside the application scope");
    }
}
static NSDictionary *StateMobileFingerprint(NSString *mode, NSDictionary *target, NSDictionary *request) {
    Require(getuid() == 501 && geteuid() == 501, @"Fingerprint preferences require the mobile user");
    NSString *identifier = target[@"bundleID"]; ShadowSettings *settings = ShadowSettings.sharedInstance; NSUserDefaults *defaults = settings.userDefaults;
    Require([defaults synchronize], @"Cannot read current fingerprint preferences"); NSDictionary *app = [defaults dictionaryForKey:identifier];
    if ([mode isEqual:@"state-fingerprint-reset-baseline"]) {
        Require(getppid() == keychainParent && TargetStopped(target), @"The application must remain stopped while directory metadata is reset");
        Require(!request[@"apply"] || [@[@NO, @YES] containsObject:request[@"apply"]], @"Invalid directory reset phase");
        return StateResetDocuments(target, defaults, app ?: @{}, [request[@"apply"] boolValue]);
    }
    Require(SHDWFingerprintApplicationIsRegistered(app), @"The selected application is not registered in Shadow");
    if ([mode isEqual:@"state-registration"]) return @{@"registered":@YES};
    if ([mode isEqual:@"state-fingerprint-identity"]) {
        id data = app[@"Fingerprint_Data"]; id value = [data isKindOfClass:NSDictionary.class] ? data[@"VendorIdentifier"] : nil;
        return @{@"idfv":[value isKindOfClass:NSString.class] ? value : @""};
    }
    if ([mode isEqual:@"state-fingerprint-reset-check"]) {
        Require(SHDWFingerprintApplicationEnabled(app),@"Fingerprint is disabled.");
        NSError *failure = nil;
        NSDictionary *gps = [SHDWFingerprintStore.sharedStore prepareGPSForApplication:identifier error:&failure];
        Require(gps != nil, failure.localizedDescription ?: @"Could not prepare the GPS fingerprint.");
        return @{@"ready":@YES, @"gps":gps};
    }
    if ([mode isEqual:@"state-fingerprint-reset"]) {
        Require(getppid()==keychainParent && TargetStopped(target),@"The application must remain stopped before resetting its fingerprint");
        Require(SHDWFingerprintApplicationEnabled(app),@"Fingerprint is disabled.");
        NSString *expected=request[@"idfv"];
        Require([app[@"Fingerprint_Data"][@"VendorIdentifier"] isEqual:expected],@"The application identity changed before fingerprint reset.");
        SHDWFingerprintStore *store=SHDWFingerprintStore.sharedStore;NSError *failure=nil;
        NSDictionary *gps = request[@"gps"];
        Require([gps isKindOfClass:NSDictionary.class], @"Fingerprint GPS preparation is missing.");
        BOOL locked=[store lockedForApplication:identifier],refreshed=NO;
        @try {
            Require(!locked || [store setLocked:NO forApplication:identifier error:&failure],failure.localizedDescription ?: @"Cannot unlock fingerprint");
            refreshed=[store refreshApplication:identifier replaceBackedData:YES preparedGPS:gps error:&failure];
            Require(refreshed,failure.localizedDescription ?: @"Cannot refresh fingerprint");
        } @finally {
            if(!refreshed && locked && ![store lockedForApplication:identifier])Require([store setLocked:YES forApplication:identifier error:&failure],@"Cannot restore fingerprint lock");
        }
        Require([defaults synchronize],@"Cannot verify reset fingerprint");
        NSDictionary *updated=[defaults dictionaryForKey:identifier];
        NSString *idfv=updated[@"Fingerprint_Data"][@"VendorIdentifier"];
        Require([[NSUUID alloc]initWithUUIDString:idfv] && ![idfv isEqual:expected] && SHDWFingerprintApplicationLocked(updated),@"Reset fingerprint verification failed");
        return @{@"idfv":idfv,@"locked":@YES};
    }
    if ([mode isEqual:@"state-fingerprint-capture"]) {
        NSDictionary *data = app[@"Fingerprint_Data"], *configuration = app[@"Fingerprint_Config"];
        Require([data isKindOfClass:NSDictionary.class] && [configuration isKindOfClass:NSDictionary.class] &&
            [NSPropertyListSerialization propertyList:@[data, configuration] isValidForFormat:NSPropertyListBinaryFormat_v1_0], @"Fingerprint preferences cannot be archived");
        NSMutableDictionary *result = [@{@"data":data, @"configuration":configuration, @"locked":@(SHDWFingerprintApplicationLocked(app))} mutableCopy];
        if (app[@"Fingerprint_ResetBaseline"]) {
            Require(SHDWFingerprintResetBaselineValid(app[@"Fingerprint_ResetBaseline"]), @"Invalid directory reset baseline");
            result[@"resetBaseline"] = StateCaptureDocumentsBaseline(target, app[@"Fingerprint_ResetBaseline"]);
        }
        NSString *digest = [SHDWFingerprintStore deviceFingerprintForData:data]; if (digest) result[@"digest"] = digest;
        return result;
    }
    NSDictionary *fingerprint = request[@"fingerprint"];
    StateValidateFingerprint(fingerprint, target);
    if ([mode isEqual:@"state-fingerprint-validate"]) return @{@"validated":@YES};
    Require([mode isEqual:@"state-fingerprint-restore"] && getppid() == keychainParent && TargetStopped(target), @"The application must remain stopped before restoring its fingerprint");
    NSMutableDictionary *updated = [app mutableCopy]; updated[@"Fingerprint_Data"] = fingerprint[@"data"]; updated[@"Fingerprint_Config"] = fingerprint[@"configuration"]; updated[@"Fingerprint_Locked"] = @YES;
    if (fingerprint[@"resetBaseline"]) updated[@"Fingerprint_ResetBaseline"] = StateRebindDocumentsBaseline(target, fingerprint[@"resetBaseline"]);
    [defaults setObject:updated forKey:identifier]; Require([defaults synchronize], @"Cannot persist the restored fingerprint");
    Require([[defaults dictionaryForKey:identifier] isEqual:updated], @"Restored fingerprint preferences failed readback"); return @{@"restored":@YES, @"locked":@YES};
}
static NSDictionary *StateWorker(NSString *mode, NSDictionary *target, NSString *directory) {
    Require([@[@"state-export", @"state-validate", @"state-restore", @"state-registration", @"state-fingerprint-reset", @"state-fingerprint-reset-check", @"state-fingerprint-reset-baseline", @"state-fingerprint-capture", @"state-fingerprint-identity", @"state-fingerprint-validate", @"state-fingerprint-restore", @"state-preferences-capture", @"state-preferences-validate", @"state-preferences-restore"] containsObject:mode], @"Unknown scoped application state worker");
    NSDictionary *request = @{}; NSString *path = [directory stringByAppendingPathComponent:@"request.plist"]; struct stat st;
    if (!lstat(path.fileSystemRepresentation, &st)) {
        Require(S_ISREG(st.st_mode) && st.st_uid == 0 && st.st_nlink == 1 && (st.st_mode & 0777) == 0600 && st.st_size > 0 && st.st_size <= (off_t)StateFrameLimit, @"Unsafe scoped application state request");
        id value = StateDecode([NSData dataWithContentsOfFile:path]); Require([value isKindOfClass:NSDictionary.class], @"Invalid scoped worker request"); request = value;
    } else Require(errno == ENOENT, @"Cannot inspect scoped worker request");
    Require(StateRequestData(request) != nil, @"Application state payload exceeds its size limit");
    Require(!setgroups(0, NULL) && !setgid(501) && !setuid(501) && getuid() == 501 && geteuid() == 501, @"Cannot enter the mobile application state context");
    id value;
    if ([mode hasPrefix:@"state-fingerprint-"] || [mode isEqual:@"state-registration"]) value = StateMobileFingerprint(mode, target, request);
    else if ([mode hasPrefix:@"state-preferences-"]) {
        Require(getppid() == keychainParent && TargetStopped(target), @"The application must remain stopped while preferences are accessed");
        if ([mode isEqual:@"state-preferences-capture"]) value = StateCapturePreferences(target);
        else {
            if ([mode isEqual:@"state-preferences-restore"]) StateRestorePreferences(request[@"preferences"], target);
            else StateValidatePreferences(request[@"preferences"], target);
            value = @{@"validated":@YES};
        }
    } else {
        Require(getppid() == keychainParent && TargetStopped(target), @"The application restarted before its credentials could be accessed");
        NSArray *groups = ValidatedKeychainScope(target), *records = request[@"records"];
        if ([mode isEqual:@"state-export"]) value = StateExportRecords(groups);
        else {
            // Replacement validation is shared with the writer and runs once per call.
            NSArray *current = StateExportRecords(groups);
            if ([mode isEqual:@"state-restore"]) StateRestoreRecords(records, current, groups);
            else StateValidateReplacement(records, current, groups);
            value = @{@"validated":@YES, @"restored":@([mode isEqual:@"state-restore"])};
        }
    }
    NSString *payloadKey = [mode isEqual:@"state-export"] ? @"records" : [mode isEqual:@"state-preferences-capture"] ? @"preferences" : [mode isEqual:@"state-fingerprint-capture"] ? @"fingerprint" : nil;
    if (payloadKey) Require(StateRequestData(@{payloadKey:value}) != nil, @"Captured application state exceeds its restore size limit");
    return @{@"ok":@YES, @"result":[StateEncode(value) base64EncodedStringWithOptions:0]};
}
static id StateWorkerValue(SHDWScopedWorker *worker, NSDictionary *target, NSString *mode, NSDictionary *request) {
    NSDictionary *response = worker ? [worker runForTarget:target mode:mode request:request] : ScopedWorker(target, mode, request); NSString *encoded = response[@"result"];
    Require([encoded isKindOfClass:NSString.class] && encoded.length <= StateEncodedOutputLimit, @"Scoped application state response is invalid");
    NSData *data = [[NSData alloc] initWithBase64EncodedString:encoded options:0];
    Require(data && data.length <= StatePayloadLimit, @"Scoped application state payload exceeds its size limit");
    return StateDecode(data);
}
static BOOL StateFailure(NSError **error, NSException *exception) {
    if (error) *error = [NSError errorWithDomain:SHDWAppStateErrorDomain code:40 userInfo:@{NSLocalizedDescriptionKey:exception.reason ?: @"Application state operation failed",@"errorCode":exception.userInfo[@"errorCode"] ?: @"operation_failed"}]; return NO;
}
@interface NativeStateBackend : NSObject <SHDWAppStateBackend>
@property(nonatomic, strong) NSMutableDictionary *queries;
@property(nonatomic, strong) SHDWScopedWorker *restoreWorker;
@property(nonatomic, copy) SHDWStateProgress prepareRestoreWorkerProgress;
@end
static NSString *StateReadICloudAppleID(void) {
    @try {
        static dispatch_once_t once;
        static Class accountStoreClass;
        dispatch_once(&once, ^{
            if (dlopen("/System/Library/Frameworks/Accounts.framework/Accounts", RTLD_LAZY | RTLD_LOCAL) &&
                dlopen("/System/Library/PrivateFrameworks/AppleAccount.framework/AppleAccount", RTLD_LAZY | RTLD_LOCAL))
                accountStoreClass = NSClassFromString(@"ACAccountStore");
        });
        id store = [accountStoreClass new];
        SEL primary = sel_registerName("aa_primaryAppleAccount");
        SEL username = sel_registerName("username");
        id account = [store respondsToSelector:primary] ? ((id(*)(id, SEL))objc_msgSend)(store, primary) : nil;
        return [account respondsToSelector:username] ? ((id(*)(id, SEL))objc_msgSend)(account, username) : nil;
    } @catch (__unused NSException *exception) {
        return nil;
    }
}
@implementation NativeStateBackend
- (instancetype)init { if ((self = [super init])) _queries = [NSMutableDictionary new]; return self; }
- (NSString *)currentICloudAppleID {
    __block NSString *appleID = nil;
    dispatch_semaphore_t completed = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        appleID = StateReadICloudAppleID();
        dispatch_semaphore_signal(completed);
    });
    return dispatch_semaphore_wait(completed, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0 ? appleID : nil;
}
- (NSDictionary *)resolveBundle:(NSString *)bundleID error:(NSError **)error {
    @try {
        NSDictionary *scope = Resolve(bundleID), *authority = scope[@"target"];
        RequireKeychainOwnership(authority);
        RequireContainerOwnership(authority); ValidatedKeychainScope(authority);
        NSDictionary *info = ReadPlist([authority[@"bundlePath"] stringByAppendingPathComponent:@"Info.plist"]); NSString *version = info[@"CFBundleShortVersionString"], *build = info[@"CFBundleVersion"];
        Require([version isKindOfClass:NSString.class] && version.length && [build isKindOfClass:NSString.class] && build.length, @"The installed application's version is unavailable");
        NSMutableDictionary *containers = [NSMutableDictionary new];
        for (NSDictionary *container in authority[@"containers"]) { NSString *identifier = container[@"identifier"], *key = [identifier isEqual:bundleID] ? @"data" : [@"scope-" stringByAppendingString:identifier]; Require(!containers[key], @"Duplicate application container identity"); containers[key] = container[@"path"]; }
        NSMutableArray *external = [NSMutableArray new];
        for (NSString *identifier in authority[@"identifiers"]) {
            Require(BundleIdentifier(identifier), @"Invalid external storage application identifier");
            for (NSString *relative in @[@"WebKit", @"HTTPStorages", @"Cookies", @"Caches", @"Saved Application State"]) {
                NSString *parent = [@"/private/var/mobile/Library" stringByAppendingPathComponent:relative];
                [external addObject:[parent stringByAppendingPathComponent:identifier]];
                if ([relative isEqual:@"Cookies"]) [external addObject:[parent stringByAppendingPathComponent:[identifier stringByAppendingString:@".binarycookies"]]];
                if ([relative isEqual:@"Saved Application State"]) [external addObject:[parent stringByAppendingPathComponent:[identifier stringByAppendingString:@".savedState"]]];
            }
        }
        if (!self.queries[bundleID]) self.queries[bundleID] = PreferenceQueries(authority);
        return @{@"bundleID":bundleID, @"token":Hash(@{ @"authority":scope[@"token"], @"version":version, @"build":build }), @"version":version, @"build":build, @"containers":containers, @"externalPaths":external, @"keychainGroups":authority[@"keychainGroups"], @"authority":authority};
    } @catch (NSException *exception) { StateFailure(error, exception); return nil; }
}
static void RequireStateTargetAuthority(NSDictionary *authority) {
        for (NSDictionary *container in authority[@"containers"]) {
            struct stat st; NSString *path = container[@"path"];
            Require(!lstat(path.fileSystemRepresentation, &st) && S_ISDIR(st.st_mode) && (uint64_t)st.st_dev == [container[@"device"] unsignedLongLongValue] && st.st_ino == [container[@"inode"] unsignedLongLongValue] && [Canonical(path) isEqual:path], @"An application container changed during the operation");
        }
        for (NSDictionary *executable in authority[@"executables"]) {
            struct stat st; Require(!lstat([executable[@"path"] fileSystemRepresentation], &st) && S_ISREG(st.st_mode) && st.st_ino == [executable[@"inode"] unsignedLongLongValue] && st.st_size == [executable[@"size"] longLongValue] && st.st_mtime == [executable[@"modified"] longLongValue], @"The installed application changed during the operation");
        }
}
- (BOOL)assertStopped:(NSDictionary *)target error:(NSError **)error {
    @try {
        NSDictionary *authority = target[@"authority"];
        Require(TargetStopped(authority), @"The application or an extension restarted during the operation");
        RequireStateTargetAuthority(authority);
        return YES;
    } @catch (NSException *exception) { return StateFailure(error, exception); }
}
- (BOOL)stopTarget:(NSDictionary *)target error:(NSError **)error {
    @try { StateParent(); Stop(target[@"authority"]); return [self assertStopped:target error:error]; } @catch (NSException *exception) { return StateFailure(error, exception); }
}
- (BOOL)stopTarget:(NSDictionary *)target settleFor:(NSTimeInterval)duration error:(NSError **)error {
    @try {
        NSDictionary *authority = target[@"authority"];
        StopAndSettle(authority, duration, ^{
            StateParent();
            RequireStateTargetAuthority(authority);
        });
        return [self assertStopped:target error:error];
    } @catch (NSException *exception) { return StateFailure(error, exception); }
}
- (BOOL)waitForStoppedTarget:(NSDictionary *)target duration:(NSTimeInterval)duration error:(NSError **)error {
    @try {
        StateParent();
        NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + duration;
        for (;;) {
            StateParent();
            if (![self assertStopped:target error:error]) return NO;
            NSTimeInterval remaining = deadline - NSProcessInfo.processInfo.systemUptime;
            if (remaining <= 0) return YES;
            [NSThread sleepForTimeInterval:MIN(0.5, remaining)];
        }
    } @catch (NSException *exception) { return StateFailure(error, exception); }
}
- (BOOL)flushPreferencesForTarget:(NSDictionary *)target error:(NSError **)error {
    @try {
        StateParent();
        Require([self assertStopped:target error:error], @"The application must remain stopped while preferences are synchronized");
        NSArray *before = self.queries[target[@"bundleID"]] ?: @[]; NSMutableOrderedSet *queries = [NSMutableOrderedSet orderedSetWithArray:before]; [queries addObjectsFromArray:PreferenceQueries(target[@"authority"])];
        self.queries[target[@"bundleID"]] = queries.array; PreferenceCache(queries.array, NO, YES); return [self assertStopped:target error:error];
    } @catch (NSException *exception) { return StateFailure(error, exception); }
}
- (NSString *)currentVendorIdentifierForTarget:(NSDictionary *)target error:(NSError **)error {
    @try {
        if (self.prepareRestoreWorkerProgress) {
            self.prepareRestoreWorkerProgress(@{@"phase":@"restore", @"stage":@"prepare-worker"});
            self.restoreWorker = PrepareScopedWorker(target[@"authority"]);
            self.prepareRestoreWorkerProgress(@{@"phase":@"restore", @"stage":@"read-identity"});
            self.prepareRestoreWorkerProgress = nil;
        }
        id value = StateWorkerValue(self.restoreWorker, target[@"authority"], @"state-fingerprint-identity", nil)[@"idfv"];
        Require([value isKindOfClass:NSString.class], @"Cannot read the current application IDFV.");
        return value;
    }
    @catch (NSException *exception) { StateFailure(error, exception); return nil; }
}
- (NSDictionary *)capturePreferencesForTarget:(NSDictionary *)target error:(NSError **)error {
    @try { id result = StateWorkerValue(self.restoreWorker, target[@"authority"], @"state-preferences-capture", nil); Require([result isKindOfClass:NSDictionary.class], @"Invalid captured application preferences"); return result; } @catch (NSException *exception) { StateFailure(error, exception); return nil; }
}
- (BOOL)validatePreferences:(NSDictionary *)preferences target:(NSDictionary *)target error:(NSError **)error {
    @try { StateValidatePreferences(preferences, target[@"authority"]); return YES; } @catch (NSException *exception) { return StateFailure(error, exception); }
}
- (BOOL)restorePreferences:(NSDictionary *)preferences target:(NSDictionary *)target error:(NSError **)error {
    @try { StateParent(); Require([self assertStopped:target error:error], @"The application must remain stopped before preferences are restored"); mutated = YES; StateWorkerValue(self.restoreWorker, target[@"authority"], @"state-preferences-restore", @{@"preferences":preferences}); return YES; } @catch (NSException *exception) { return StateFailure(error, exception); }
}
- (NSArray *)captureKeychainForTarget:(NSDictionary *)target error:(NSError **)error {
    @try { Require([self assertStopped:target error:error], @"The application must remain stopped while credentials are captured"); id records = StateWorkerValue(self.restoreWorker, target[@"authority"], @"state-export", nil); Require([records isKindOfClass:NSArray.class], @"Invalid captured credentials"); return records; } @catch (NSException *exception) { StateFailure(error, exception); return nil; }
}
- (BOOL)validateKeychain:(NSArray *)records target:(NSDictionary *)target error:(NSError **)error {
    @try { Require([self assertStopped:target error:error], @"The application must remain stopped while credentials are checked"); StateWorkerValue(self.restoreWorker, target[@"authority"], @"state-validate", @{@"records":records}); return YES; } @catch (NSException *exception) { return StateFailure(error, exception); }
}
- (BOOL)validateKeychain:(NSArray *)records againstCapturedKeychain:(NSArray *)current
                   target:(NSDictionary *)target error:(NSError **)error {
    @try {
        StateValidateReplacement(records, current, ValidatedKeychainScope(target[@"authority"]));
        return YES;
    } @catch (NSException *exception) { return StateFailure(error, exception); }
}
- (BOOL)restoreKeychain:(NSArray *)records target:(NSDictionary *)target error:(NSError **)error {
    @try { StateParent(); Require([self assertStopped:target error:error], @"The application must remain stopped before credentials are restored"); mutated = YES; StateWorkerValue(self.restoreWorker, target[@"authority"], @"state-restore", @{@"records":records}); return YES; } @catch (NSException *exception) { return StateFailure(error, exception); }
}
- (NSDictionary *)captureFingerprintForTarget:(NSDictionary *)target error:(NSError **)error {
    @try { id fingerprint = StateWorkerValue(self.restoreWorker, target[@"authority"], @"state-fingerprint-capture", nil); Require([fingerprint isKindOfClass:NSDictionary.class], @"Invalid captured fingerprint"); return fingerprint; } @catch (NSException *exception) { StateFailure(error, exception); return nil; }
}
- (BOOL)validateFingerprint:(NSDictionary *)fingerprint target:(NSDictionary *)target error:(NSError **)error {
    @try { StateValidateFingerprint(fingerprint, target[@"authority"]); return YES; } @catch (NSException *exception) { return StateFailure(error, exception); }
}
- (BOOL)restoreFingerprint:(NSDictionary *)fingerprint target:(NSDictionary *)target error:(NSError **)error {
    @try { StateParent(); Require([self assertStopped:target error:error], @"The application must remain stopped before its fingerprint is restored"); mutated = YES; StateWorkerValue(self.restoreWorker, target[@"authority"], @"state-fingerprint-restore", @{@"fingerprint":fingerprint}); return YES; } @catch (NSException *exception) { return StateFailure(error, exception); }
}
@end
static NSString *StateCatalogCurrentIDFV(NativeStateBackend *backend, NSDictionary *target, NSError **error) {
    NSString *value = [backend currentVendorIdentifierForTarget:target error:error];
    if (!value.length) return value;
    NSString *canonical = [[NSUUID alloc] initWithUUIDString:value].UUIDString;
    if (!canonical && error)
        *error = [NSError errorWithDomain:SHDWAppStateErrorDomain code:1
                                userInfo:@{NSLocalizedDescriptionKey:@"Invalid current IDFV"}];
    return canonical;
}

static NSArray *StateConciseCatalog(NSArray *catalog) {
    NSMutableArray *result = [NSMutableArray new];
    for (NSDictionary *manifest in catalog) {
        NSError *failure=nil;
        NSDictionary *entry=SHDWAppStateCatalogEntry(manifest,&failure);
        Require(entry!=nil,failure.localizedDescription ?: @"Invalid backup archive size");
        [result addObject:entry];
    }
    return result;
}
static NSString *StateExternalIdentity(id settings) {
    NSString *current=@"";if(settings){Require([settings isKindOfClass:NSDictionary.class],@"Invalid Shadow settings");id fingerprint=settings[@"Fingerprint_Data"];if(fingerprint){Require([fingerprint isKindOfClass:NSDictionary.class],@"Invalid Shadow fingerprint");id identity=fingerprint[@"VendorIdentifier"];if(identity){Require([identity isKindOfClass:NSString.class],@"Invalid current IDFV");current=[[NSUUID alloc]initWithUUIDString:identity].UUIDString;Require(current.length>0,@"Invalid current IDFV");}}}return current;
}
static NSString *StateReadExternalIdentity(NSString *identifier) {
    Require(CFPreferencesSynchronize(CFSTR(SHADOW_PREFS_PLIST),CFSTR("mobile"),kCFPreferencesAnyHost),@"Cannot synchronize current Shadow identity");
    CFPropertyListRef value=CFPreferencesCopyValue((__bridge CFStringRef)identifier,CFSTR(SHADOW_PREFS_PLIST),CFSTR("mobile"),kCFPreferencesAnyHost);
    return StateExternalIdentity(CFBridgingRelease(value));
}
static NSDictionary *StateErrorTerminal(NSError *error) {
    NSMutableDictionary *value=[@{@"ok":@NO,@"error":error.localizedDescription?:@"Application state operation failed",@"errorCode":error.userInfo[@"errorCode"]?:([error.domain isEqual:SHDWStateArchiveErrorDomain]?@"invalid_archive":@"operation_failed"),@"sourceDomain":error.domain?:SHDWAppStateErrorDomain,@"sourceCode":@(error?error.code:1),@"details":failureDetails?:@{},@"partial":@([error.userInfo[@"stateMayBePartial"]boolValue]),@"stateMayBePartial":@([error.userInfo[@"stateMayBePartial"]boolValue]),@"outcomeUnknown":@([error.userInfo[@"outcomeUnknown"]boolValue])} mutableCopy];
    if(error.userInfo[@"backupIDFV"])value[@"backupIDFV"]=error.userInfo[@"backupIDFV"];
    if(error.userInfo[@"step"])value[@"step"]=error.userInfo[@"step"];
    NSError *underlying=error.userInfo[NSUnderlyingErrorKey];if([underlying.domain isEqual:NSPOSIXErrorDomain])value[@"posixCode"]=@(underlying.code);
    if([value[@"outcomeUnknown"]boolValue])value[@"errorCode"]=@"outcome_unknown";
    return value;
}
#import "StateFingerprintQuery.inc"
static BOOL StateExternalAction(NSString *action) { return [@[@"capabilities",@"externalActiveFingerprint",@"externalBackupOverview",@"externalCatalog",@"externalQueryCatalog",@"externalBackupDetail",@"externalEdit",@"exportState",@"importState",@"externalDelete",@"externalVerify",@"externalClaim",@"externalRelease",@"externalOwnership",@"cookieGet",@"cookieSet"] containsObject:action]; }
static NSDictionary *StateSavedAction(SHDWAppStateStore *store,NSString *bundle,NSString *action,NSDictionary *request,NSError **error) {
    if([action isEqual:@"externalClaim"])return [store claimBundle:bundle idfv:request[@"idfv"] error:error];
    if([action isEqual:@"externalRelease"])return [store releaseBundle:bundle idfv:request[@"idfv"] error:error];
    if([action isEqual:@"externalOwnership"])return [store ownershipBundle:bundle idfv:request[@"idfv"] error:error];
    if([action isEqual:@"externalDelete"])return [store deleteBundle:bundle idfv:request[@"idfv"] error:error]?@{@"deleted":@YES,@"idfv":[[NSUUID alloc]initWithUUIDString:request[@"idfv"]].UUIDString}:nil;
    return [store recheckBundle:bundle idfv:request[@"idfv"] error:error]?@{@"verified":@YES}:nil;
}
static NSDictionary *StateExternalPage(NSDictionary *page, NSString *bundle) {
    NSMutableArray *items = [NSMutableArray new];
    for (NSDictionary *value in page[@"items"]) {
        NSMutableDictionary *item = [value mutableCopy]; [item removeObjectForKey:@"Fingerprint_Data"]; [items addObject:item];
    }
    NSMutableDictionary *result = [@{@"bundle_id":bundle, @"current_idfv":page[@"currentIDFV"] ?: @"", @"backups":items,
        @"total":page[@"total"] ?: @0, @"next_offset":page[@"nextOffset"] ?: @0, @"has_more":page[@"hasMore"] ?: @NO,
        @"restore_pending":page[@"restorePending"] ?: @NO} mutableCopy];
    for (NSString *key in @[@"currentSnapshot", @"recoverySnapshot"]) {
        NSMutableDictionary *item = [page[key] mutableCopy] ?: [NSMutableDictionary new]; [item removeObjectForKey:@"Fingerprint_Data"];
        result[[key isEqual:@"currentSnapshot"] ? @"current_snapshot" : @"recovery_snapshot"] = item;
    }
    return result;
}
static NSArray<NSString *> *StateExternalKeys(NSString *action) {
    if ([action isEqual:@"externalBackupDetail"]) return @[@"idfv"];
    if ([action isEqual:@"externalQueryCatalog"]) { NSMutableArray *keys=[SHDWAppStateCatalogQueryKeys() mutableCopy]; [keys removeObject:@"refresh"]; return keys; }

    if ([action isEqual:@"exportState"]) return @[@"idfv", @"part", @"stateSHA", @"requester"];
    if ([action isEqual:@"importState"]) return @[@"idfv", @"manifest", @"state", @"expectedManifestSHA", @"requester"];
    if ([action isEqual:@"externalEdit"]) return @[@"idfv", @"metadata", @"requester"];
    if ([action isEqual:@"externalDelete"] || [action isEqual:@"externalVerify"]) return @[@"idfv", @"requester"];
    if ([@[@"externalClaim", @"externalRelease", @"externalOwnership"] containsObject:action]) return @[@"idfv"];
    if ([action isEqual:@"cookieGet"]) return @[@"idfv", @"url", @"requester"];
    if ([action isEqual:@"cookieSet"]) return @[@"idfv", @"url", @"setCookies", @"requester"];
    return @[];
}

static NSArray<NSString *> *StateActionKeys(NSString *action) {
    if ([action isEqual:@"queryCatalog"]) return SHDWAppStateCatalogQueryKeys();
    if ([action isEqual:@"catalog"]) return @[@"includeCurrentIDFV"];
    if ([action isEqual:@"backup"]) return @[@"metadata"];
    if ([action isEqual:@"restore"]) return @[@"idfv", @"saveCurrent"];
    if ([action isEqual:@"edit"]) return @[@"idfv", @"metadata"];
    if ([action isEqual:@"editBusiness"]) return @[@"idfv", @"business"];
    if ([action isEqual:@"setDeleteLocked"]) return @[@"idfv", @"deleteLocked"];
    return @[@"idfv"];
}

static NSDictionary *StateExternalCommand(NSString *identifier, NSString *action, NSDictionary *request) {
    stateFailureCode = @"invalid_request";
    NSArray *allowed = StateExternalKeys(action);
    for (id key in request) Require([allowed containsObject:key], @"Unknown external application state option");
    if (request[@"requester"]) Require([@[@"phone", @"rv"] containsObject:request[@"requester"]], @"Invalid backup requester");
    if ([action isEqual:@"externalQueryCatalog"]) Require([SHDWAppStateStore validateCatalogQuery:request error:NULL], @"Invalid backup query.");
    if ([action isEqual:@"externalBackupDetail"]) Require([[NSUUID alloc] initWithUUIDString:[request[@"idfv"] isKindOfClass:NSString.class] ? request[@"idfv"] : @""] != nil, @"Invalid backup identity.");
    NSError *error=nil;id result=nil;
    if([action isEqual:@"capabilities"])result=@{@"apiVersion":@1,@"format":@"ShadowAppState2",@"operations":@[@"externalActiveFingerprint",@"externalBackupOverview",@"externalCatalog",@"externalQueryCatalog",@"externalBackupDetail",@"externalEdit",@"exportState",@"importState",@"backup",@"backupAndReset",@"discardAndReset",@"restore",@"externalDelete",@"externalVerify",@"externalClaim",@"externalRelease",@"externalOwnership",@"cookieGet",@"cookieSet"]};
    else if([action isEqual:@"externalActiveFingerprint"]) {
        stateFailureCode=@"permission_denied";Require(geteuid()==0,@"Cannot enter fingerprint settings context");
        stateFailureCode=@"operation_failed";int lock=SessionLockForAccess(identifier,NO);
        @try { result=StateActiveFingerprint(identifier); } @finally { close(lock); }
    }
    else {
        stateFailureCode=@"permission_denied";Require(geteuid()==0,@"Cannot enter backup storage context");
        BOOL reading = [@[@"externalBackupOverview", @"externalCatalog", @"externalQueryCatalog", @"externalBackupDetail", @"exportState",
                          @"externalVerify", @"externalOwnership"] containsObject:action];
        stateFailureCode = @"operation_failed";
        int lock = SessionLockForAccess(identifier, !reading);
        @try {
            NativeStateBackend *backend=[NativeStateBackend new];
            struct stat storageInfo;BOOL missing=reading&&lstat(StateStorage.fileSystemRepresentation,&storageInfo)&&errno==ENOENT;
            SHDWAppStateStore *store=missing?nil:[[SHDWAppStateStore alloc]initWithRoot:StateStorage ownerUID:501 ownerGID:501 backend:backend readOnly:reading error:&error];
            if (missing && [action isEqual:@"externalQueryCatalog"]) result=StateExternalPage(@{@"currentIDFV":StateReadExternalIdentity(identifier)}, identifier);
            if(missing&&[action isEqual:@"externalBackupOverview"])result=@{@"format":@"ShadowBackupOverview1",@"bundle_id":identifier,@"backup_count":@0,@"phone_count":@0,@"rv_count":@0,@"total_size_bytes":@0,@"latest_backup_at":@""};
            if(missing&&[action isEqual:@"externalCatalog"])result=@{@"bundle_id":identifier,@"current_idfv":StateReadExternalIdentity(identifier),@"backups":@[]};
            if(missing&&!result)error=[NSError errorWithDomain:SHDWAppStateErrorDomain code:1 userInfo:@{NSLocalizedDescriptionKey:@"Snapshot is unavailable.",@"errorCode":@"snapshot_unavailable"}];
            if(store){
                store.requester=request[@"requester"]?:@"phone";
                store.currentIdentityProvider=^NSString *(NSString *bundle){return StateReadExternalIdentity(bundle);};
                if([action isEqual:@"externalVerify"])store.progressHandler=StateProgressHandler(^(NSDictionary *frame){StateOutput(frame);});
                if ([action isEqual:@"externalQueryCatalog"]) {
                    NSString *current=StateReadExternalIdentity(identifier);
                    store.currentIdentityProvider=^NSString *(NSString *bundle){(void)bundle;return current;};
                    NSDictionary *page=[store queryCatalogBundle:identifier query:request error:&error];
                    if (page) result=StateExternalPage(page,identifier);
                } else if ([action isEqual:@"externalBackupDetail"]) {
                    NSString *current=StateReadExternalIdentity(identifier);
                    store.currentIdentityProvider=^NSString *(NSString *bundle){(void)bundle;return current;};
                    NSDictionary *entry=[store backupDetailBundle:identifier idfv:request[@"idfv"] error:&error];
                    if (entry) result=@{@"bundle_id":identifier,@"backup":entry};
                } else if([action isEqual:@"externalBackupOverview"])result=[store backupOverviewBundle:identifier error:&error];
                else if ([@[@"cookieGet", @"cookieSet"] containsObject:action]) {
                    if ([action isEqual:@"cookieSet"] && ![request[@"setCookies"] isKindOfClass:NSArray.class]) {
                        error = [NSError errorWithDomain:SHDWAppStateErrorDomain code:1 userInfo:@{NSLocalizedDescriptionKey:@"Expected Set-Cookie headers.", @"errorCode":@"invalid_request"}];
                    } else result = [store cookiesBundle:identifier idfv:request[@"idfv"] URL:request[@"url"]
                        setCookies:[action isEqual:@"cookieSet"] ? request[@"setCookies"] : nil error:&error];
                }
                else if([action isEqual:@"externalCatalog"]){
                    NSString *current = StateReadExternalIdentity(identifier);
                    store.currentIdentityProvider = ^NSString *(NSString *bundle) { (void)bundle; return current; };
                    NSArray *catalog = [store catalogBundle:identifier error:&error];
                    if (catalog) result = @{@"bundle_id":identifier, @"current_idfv":current, @"backups":StateConciseCatalog(catalog)};
                }else if([action isEqual:@"exportState"])result=[store exportBundle:identifier idfv:request[@"idfv"] part:request[@"part"] expectedStateSHA:request[@"stateSHA"] error:&error];
                else if([action isEqual:@"importState"]){if([store importBundle:identifier idfv:request[@"idfv"] manifest:request[@"manifest"] state:request[@"state"] expectedManifestSHA:request[@"expectedManifestSHA"] error:&error])result=@{@"imported":@YES};}
                else if([@[@"externalDelete",@"externalVerify",@"externalClaim",@"externalRelease",@"externalOwnership",@"cookieGet",@"cookieSet"]containsObject:action])result=StateSavedAction(store,identifier,action,request,&error);
                else if([store editBundle:identifier idfv:request[@"idfv"] metadata:request[@"metadata"] error:&error])result=@{@"edited":@YES};
            }
        } @finally{close(lock);}
    }
    if(!result)return StateErrorTerminal(error);
    NSData *data=[NSPropertyListSerialization dataWithPropertyList:result format:NSPropertyListBinaryFormat_v1_0 options:0 error:&error];Require(data&&data.length<=96*1024*1024,@"External response exceeds size limit");return @{@"ok":@YES,@"result":[data base64EncodedStringWithOptions:0]};
}
static NSDictionary *StateCommand(int argc, const char *argv[]) {
    stateFailureCode=@"invalid_request";
    stateInitiatingParent = getppid(); StateParent();
    Require(argc == 4 || argc == 5, @"Expected an application state action and an optional encoded request");
    NSString *identifier = [NSString stringWithUTF8String:argv[2]], *action = [NSString stringWithUTF8String:argv[3]];
    Require(BundleIdentifier(identifier) && (StateExternalAction(action) || [@[@"catalog", @"queryCatalog", @"backup", @"backupAndReset",@"discardAndReset", @"restore", @"edit", @"editBusiness", @"setDeleteLocked", @"delete", @"recheck"] containsObject:action]), @"Invalid application state action");
    if(StateExternalAction(action)) {
        NSDictionary *external=@{};
        if(argc==5){NSString *encoded=[NSString stringWithUTF8String:argv[4]];NSData *bytes=nil;
            if([encoded isEqual:@"-"]){NSMutableData *input=[NSMutableData new];char buffer[65536];for(;;){ssize_t n=read(STDIN_FILENO,buffer,sizeof(buffer));if(n<0&&errno==EINTR)continue;Require(n>=0,@"Cannot read external request");if(!n)break;Require(input.length+(NSUInteger)n<=96*1024*1024,@"External request exceeds size limit");[input appendBytes:buffer length:(NSUInteger)n];}bytes=input;}
            else {Require(encoded.length<=256*1024,@"External request exceeds size limit");bytes=[[NSData alloc]initWithBase64EncodedString:encoded options:0];}
            id value=bytes?[NSPropertyListSerialization propertyListWithData:bytes options:NSPropertyListImmutable format:NULL error:NULL]:nil;Require([value isKindOfClass:NSDictionary.class],@"Invalid external request");external=value;
        }
        return StateExternalCommand(identifier,action,external);
    }
    NSDictionary *request = @{};
    if (argc == 5) { NSString *encoded = [NSString stringWithUTF8String:argv[4]]; Require(encoded.length <= 256 * 1024, @"Application state action request is too large"); id value = StateDecode([[NSData alloc] initWithBase64EncodedString:encoded options:0]); Require([value isKindOfClass:NSDictionary.class], @"Invalid application state action request"); request = value; }
    NSArray *allowed = StateActionKeys(action);
    for (id key in request) Require([allowed containsObject:key], @"Unknown application state action option");
    if ([allowed containsObject:@"idfv"]) Require([request[@"idfv"] isKindOfClass:NSString.class], @"A saved fingerprint identifier is required");
    if ([action isEqual:@"setDeleteLocked"]) Require(request[@"deleteLocked"] && CFGetTypeID((__bridge CFTypeRef)request[@"deleteLocked"]) == CFBooleanGetTypeID(), @"Invalid deletion lock option");
    if (request[@"includeCurrentIDFV"]) Require(CFGetTypeID((__bridge CFTypeRef)request[@"includeCurrentIDFV"]) == CFBooleanGetTypeID(), @"Invalid catalog identity option");
    if (request[@"saveCurrent"]) Require([request[@"saveCurrent"] isKindOfClass:NSNumber.class] && [@[@NO, @YES] containsObject:request[@"saveCurrent"]], @"Invalid save-current option");
    if (request[@"metadata"]) { Require([request[@"metadata"] isKindOfClass:NSDictionary.class], @"Invalid backup metadata"); for (id key in request[@"metadata"]) Require([@[@"title", @"note"] containsObject:key] && [request[@"metadata"][key] isKindOfClass:NSString.class], @"Invalid backup metadata field"); }
    if ([action isEqual:@"editBusiness"]) {
        NSString *reason = SHDWAppStateBusinessError(request[@"business"]);
        Require(!reason, reason ?: @"Invalid backup business information");
    }
    stateFailureCode=@"permission_denied";Require(geteuid() == 0, @"Cannot enter the private backup storage context");
    BOOL readOnly = [@[@"catalog", @"queryCatalog", @"recheck"] containsObject:action];
    stateFailureCode=@"operation_failed";int lock = SessionLockForAccess(identifier, !readOnly);
    NativeStateBackend *backend = nil;
    @try {
        backend = [NativeStateBackend new];
        Require([Canonical(StateStorage.stringByDeletingLastPathComponent) isEqual:StateStorage.stringByDeletingLastPathComponent], @"Backup storage parent is not canonical"); NSError *error = nil;
        if ([action isEqual:@"queryCatalog"]) {
            if (![SHDWAppStateStore validateCatalogQuery:request error:&error]) return StateErrorTerminal(error);
            NSDictionary *target = [backend resolveBundle:identifier error:&error];
            if (!target) return StateErrorTerminal(error);
            NSString *current = StateCatalogCurrentIDFV(backend, target, &error);
            if (!current) return StateErrorTerminal(error);
            struct stat storageInfo;
            BOOL missing = lstat(StateStorage.fileSystemRepresentation, &storageInfo) && errno == ENOENT;
            NSDictionary *result;
            if (missing) result = @{@"items":@[], @"total":@0, @"nextOffset":@0, @"hasMore":@NO, @"currentIDFV":current, @"currentSnapshot":@{}, @"restorePending":@NO};
            else {
                SHDWAppStateStore *store = [[SHDWAppStateStore alloc] initWithRoot:StateStorage ownerUID:501 ownerGID:501 backend:backend readOnly:YES error:&error];
                if (!store) return StateErrorTerminal(error);
                store.currentIdentityProvider = ^NSString *(NSString *bundle) { (void)bundle; return current; };
                result = [store queryCatalogBundle:identifier query:request error:&error];
            }
            if (!result) return StateErrorTerminal(error);
            return @{@"ok":@YES, @"result":[StateEncode(result) base64EncodedStringWithOptions:0]};
        }
        if ([action isEqual:@"editBusiness"]) {
            SHDWAppStateStore *store = [[SHDWAppStateStore alloc] initWithRoot:StateStorage ownerUID:501 ownerGID:501 backend:backend error:&error];
            if (!store || ![store editBusinessBundle:identifier idfv:request[@"idfv"] business:request[@"business"] error:&error]) return StateErrorTerminal(error);
            return @{@"ok":@YES, @"result":[StateEncode(@{@"edited":@YES}) base64EncodedStringWithOptions:0]};
        }
        if ([action isEqual:@"setDeleteLocked"]) {
            SHDWAppStateStore *store = [[SHDWAppStateStore alloc] initWithRoot:StateStorage ownerUID:501 ownerGID:501 backend:backend error:&error];
            if (!store || ![store setDeleteLockedBundle:identifier idfv:request[@"idfv"] locked:[request[@"deleteLocked"] boolValue] error:&error]) return StateErrorTerminal(error);
            NSDictionary *result = @{@"idfv":[[NSUUID alloc] initWithUUIDString:request[@"idfv"]].UUIDString, @"deleteLocked":request[@"deleteLocked"]};
            return @{@"ok":@YES,@"result":[StateEncode(result) base64EncodedStringWithOptions:0]};
        }
        BOOL restoring = [action isEqual:@"restore"];
        BOOL resetting = [action isEqual:@"backupAndReset"] || [action isEqual:@"discardAndReset"];
        SHDWStateProgress progress = StateProgressHandler(^(NSDictionary *frame){StateOutput(frame);});
        NSDictionary *preflight = nil, *target = nil;
        if (restoring) {
            // The store checks the selected snapshot before resolving and reading the active app.
            progress(@{@"phase":@"restore", @"stage":@"open-backup"});
            backend.prepareRestoreWorkerProgress = progress;
        } else {
            target = [backend resolveBundle:identifier error:&error];
            if (!target) return StateErrorTerminal(error);
            preflight = StateWorkerValue(nil, target[@"authority"], resetting ? @"state-fingerprint-reset-check" : @"state-registration", nil);
        }
        NSDictionary *preparedGPS = resetting ? preflight[@"gps"] : nil;
        if (resetting) Require([preparedGPS isKindOfClass:NSDictionary.class], @"Fingerprint GPS preparation is missing.");
        SHDWAppStateStore *store = [[SHDWAppStateStore alloc] initWithRoot:StateStorage ownerUID:501 ownerGID:501 backend:backend error:&error]; if(!store)return StateErrorTerminal(error);
        store.usesDirectoryBackups = YES;
        store.progressHandler=progress;
        id result = nil;
        if ([action isEqual:@"catalog"]) {
            NSArray *catalog = [store catalogBundle:identifier error:&error];
            if (catalog) {
                NSArray *items = StateConciseCatalog(catalog);
                if ([request[@"includeCurrentIDFV"] boolValue]) {
                    NSString *current = StateCatalogCurrentIDFV(backend, target, &error);
                    if (!current) return StateErrorTerminal(error);
                    result = @{@"items":items, @"currentIDFV":current};
                } else {
                    result = items;
                }
            }
        }
        else if ([action isEqual:@"backup"]) { NSDictionary *manifest = [store backupBundle:identifier metadata:request[@"metadata"] error:&error]; if (manifest) result = StateConciseCatalog(@[manifest]).firstObject; }
        else if (([action isEqual:@"backupAndReset"] || [action isEqual:@"discardAndReset"])) {
            BOOL backedReset = [action isEqual:@"backupAndReset"];
            NSDictionary *(^reset)(NSDictionary *,NSError **)=^NSDictionary *(NSDictionary *resolved,NSError **resetError){
                NSDictionary *authority=resolved[@"authority"];
                NSDictionary *fileScope = nil;
                if (backedReset) {
                    NSMutableDictionary *scoped = [authority mutableCopy];
                    scoped[@"preserveInstallData"] = @YES;
                    fileScope = scoped;
                }
                NSArray *steps = backedReset ? @[@"preferences", @"files", @"web", @"keychain", @"fingerprint"] :
                    @[@"files", @"preferences", @"web", @"keychain", @"receipts", @"fingerprint"];
                NSString *expected=[[NSUUID alloc]initWithUUIDString:request[@"idfv"]].UUIDString;
                NSString *resetStage=@"prepare";
                @try {
                    StateParent();Require(TargetStopped(authority),@"The application must remain stopped before reset");
                    NSMutableOrderedSet *known = [NSMutableOrderedSet orderedSetWithArray:backend.queries[identifier] ?: @[]];
                    [known addObjectsFromArray:CleanupPreferenceQueries(authority, steps)];
                    NSArray *queries = known.array;
                    if(queries.count)PreferenceCache(queries,NO,NO);
                    for(NSString *step in steps) {
                        resetStage=step;StateParent();Require(TargetStopped(authority),@"Target application restarted; reset stopped");
                        stateFailureCode=@"idfv_mismatch";Require([StateReadExternalIdentity(identifier) isEqual:expected],@"The application identity changed during reset.");stateFailureCode=@"operation_failed";
                        StateOutput(@{@"event":@"progress",@"progress":@{@"phase":@"reset",@"stage":step}});
                        if([step isEqual:@"fingerprint"]){mutated=YES;StateWorkerValue(nil, authority,@"state-fingerprint-reset",@{@"idfv":expected, @"gps":preparedGPS});}
                        else if (backedReset && [step isEqual:@"preferences"]) {
                            mutated = YES;
                            NSDictionary *containers = StatePreferenceContainers(authority);
                            NSMutableArray *records = [NSMutableArray new];
                            for (NSDictionary *query in queries) {
                                NSString *path = query[@"container"];
                                NSString *container = path.length ? [containers allKeysForObject:path].firstObject : @"";
                                Require(container != nil, @"Cannot resolve cleanup preference scope");
                                for (NSString *host in @[@"any", @"current"])
                                    [records addObject:@{@"container":container, @"domain":query[@"domain"], @"host":host, @"values":@{}}];
                            }
                            StateWorkerValue(nil, authority, @"state-preferences-restore",
                                @{@"preferences":@{@"version":@1, @"records":records}});
                        } else CleanupRunStep(authority,step,queries,fileScope);
                    }
                    resetStage=@"verify";StateParent();StateOutput(@{@"event":@"progress",@"progress":@{@"phase":@"reset",@"stage":@"verify"}});
                    if (backedReset) {
                        // The backup covers logical preferences. Keep unrelated
                        // host-specific plists and installed-bundle receipts in place.
                        NSDictionary *preferences = StateWorkerValue(nil, authority, @"state-preferences-capture", nil);
                        for (NSDictionary *record in preferences[@"records"])
                            Require(![record[@"values"] count], @"Application preferences remained after cleanup");
                        CleanupVerify(authority, @[@"files", @"web", @"keychain", @"fingerprint"], queries, fileScope);
                    } else {
                        CleanupFinalize(authority,steps);
                        CleanupVerify(authority,steps,queries,nil);
                    }
                    return @{@"verified":@YES};
                } @catch(NSException *exception){StateFailure(resetError,exception);if(resetError&&*resetError){NSMutableDictionary *info=[(*resetError).userInfo mutableCopy];info[@"step"]=resetStage;*resetError=[NSError errorWithDomain:(*resetError).domain code:(*resetError).code userInfo:info];}return nil;}
            };
            result=[action isEqual:@"discardAndReset"] ?
                [store discardAndResetBundle:identifier expectedIDFV:request[@"idfv"] reset:reset error:&error] :
                [store backupAndResetBundle:identifier expectedIDFV:request[@"idfv"] reset:reset error:&error];
            if (result) unlink(SessionPath(identifier).fileSystemRepresentation);
        }
        else if ([action isEqual:@"restore"]) result = [store restoreBundle:identifier idfv:request[@"idfv"] saveCurrent:[request[@"saveCurrent"] boolValue] error:&error];
        else if ([action isEqual:@"edit"]) { if ([store editBundle:identifier idfv:request[@"idfv"] metadata:request[@"metadata"] error:&error]) result = @{@"edited":@YES}; }
        else if ([action isEqual:@"delete"]) { if ([store deleteBundle:identifier idfv:request[@"idfv"] error:&error]) result = @{@"deleted":@YES,@"idfv":[[NSUUID alloc]initWithUUIDString:request[@"idfv"]].UUIDString}; }
        else if ([store recheckBundle:identifier idfv:request[@"idfv"] error:&error]) result = @{@"verified":@YES};
        if (!result) return StateErrorTerminal(error);
        return @{@"ok":@YES, @"result":[StateEncode(result) base64EncodedStringWithOptions:0]};
    } @finally { [backend.restoreWorker close]; close(lock); }
}
