#import "CleanupService.h"
#import "Language.h"
#import "OwnershipDiagnostics.h"
#import "OperationCoordinator.h"
#import <Shadow/Fingerprint.h>
#import <Shadow/JBPath.h>
#import "../../../sdk/AppState/SHDWHelperTransport.h"

static NSArray<NSString *> *SHDWCleanupOrder(void) {
    return @[@"files", @"preferences", @"web", @"keychain", @"receipts", @"fingerprint"];
}
static NSError *SHDWCleanupError(NSInteger code, NSString *message, NSString *step, BOOL partial) {
    NSMutableDictionary *info = [@{NSLocalizedDescriptionKey: SHDWLocalizedText(message), @"stateMayBePartial": @(partial)} mutableCopy];
    if (step) info[@"step"] = step;
    return [NSError errorWithDomain:@"me.jjolano.shadow.cleanup" code:code userInfo:info];
}
// Only the current cleanup screen can resume its own final checks.
@interface SHDWCleanupRun : NSObject
@property(nonatomic, copy) NSArray *steps;
@property(nonatomic, copy) NSString *activeStep;
@property(nonatomic, copy) NSString *token;
@property(nonatomic, copy) NSDictionary *profile;
@property(nonatomic) BOOL finalized;
@property(nonatomic) BOOL mutated;
@end
@implementation SHDWCleanupRun
@end

@interface SHDWCleanupService ()
@property(atomic, readwrite) BOOL running;
@property(nonatomic, copy) NSString *bundleIdentifier;
@property(nonatomic, strong) SHDWCleanupRun *pendingVerification;
- (nullable NSDictionary *)invokeHelper:(NSArray<NSString *> *)arguments error:(NSError **)error;
@end

@implementation SHDWCleanupService
+ (void)disableUpdates:(NSString *)kind completion:(void (^)(BOOL, NSError *))completion {
    NSError *error = nil;
    if (![@[@"ota", @"appstore"] containsObject:kind]) {
        completion(NO, SHDWCleanupError(14, @"Invalid update setting.", nil, NO)); return;
    }
    if (![SHDWOperationCoordinator beginOperation:&error]) { completion(NO, error); return; }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        SHDWCleanupService *service = [[self alloc] initWithBundleIdentifier:@""];
        NSError *failure = nil;
        NSDictionary *result = [service invokeHelper:@[@"disable-updates", kind] error:&failure];
        dispatch_async(dispatch_get_main_queue(), ^{
            [SHDWOperationCoordinator endOperation];
            completion(result != nil, failure);
        });
    });
}
- (instancetype)initWithBundleIdentifier:(NSString *)bundleIdentifier {
    if ((self = [super init])) _bundleIdentifier = [bundleIdentifier copy];
    return self;
}
- (NSDictionary *)invokeHelper:(NSArray<NSString *> *)arguments error:(NSError **)error {
    NSString *path = JBPath(@"/usr/libexec/shadow-cleaner");
    if (!SHDWHelperAvailable(path)) {
        if (error) *error = SHDWCleanupError(10, @"The cleanup helper is unavailable. Reinstall Shadow.", nil, NO);
        return nil;
    }
    NSString *command = arguments.firstObject;
    SHDWHelperOptions options = {
        .timeout = 300,
        .frameLimit = 1024 * 1024,
        .mutating = ![command isEqual:@"inspect"] && ![command isEqual:@"recheck"],
        .partialOnInterruption = ![command isEqual:@"inspect"],
    };
    NSError *failure = nil;
    NSDictionary *reply = SHDWRunHelper(path, arguments, nil, options, nil, &failure);
    if (!reply && error) {
        NSMutableDictionary *info = [failure.userInfo mutableCopy];
        NSInteger code;
        if (failure.code == SHDWHelperStartFailed) {
            code = 11;
            info[NSLocalizedDescriptionKey] = SHDWLocalizedText(@"Unable to start cleanup.");
        } else if (failure.code == SHDWHelperInterrupted) {
            code = 12;
            info[NSLocalizedDescriptionKey] = SHDWLocalizedText(@"Cleanup did not finish. Check the current step before trying again.");
        } else {
            code = 13;
            NSString *message = info[NSLocalizedDescriptionKey] ?: @"Unable to complete cleanup.";
            info[NSLocalizedDescriptionKey] = SHDWOwnershipErrorDescription(message, info[@"helperDetails"] ?: @{});
        }
        *error = [NSError errorWithDomain:@"me.jjolano.shadow.cleanup" code:code userInfo:info];
    }
    return reply;
}
- (NSError *)refreshProfile:(SHDWFingerprintStore *)store gps:(NSDictionary *)gps original:(NSDictionary *)original {
    NSString *identifier = self.bundleIdentifier;
    BOOL wasLocked = [store lockedForApplication:identifier];
    BOOL refreshed = NO;
    NSError *error = nil;
    @try {
        if (!wasLocked || [store setLocked:NO forApplication:identifier error:&error])
            refreshed = [store refreshApplication:identifier replaceBackedData:YES preparedGPS:gps error:&error];
    } @finally {
        if (!refreshed && wasLocked && ![store lockedForApplication:identifier]) {
            NSError *lockError = nil;
            if (![store setLocked:YES forApplication:identifier error:&lockError])
                error = lockError ?: SHDWCleanupError(6, @"Unable to restore the fingerprint lock.", @"fingerprint", YES);
        }
    }
    if (error) return error;
    if (!refreshed) return SHDWCleanupError(6, @"Unable to refresh the fingerprint.", @"fingerprint", NO);
    NSDictionary *current = [store profileForBundleIdentifier:identifier];
    if (!current.count || [current isEqual:original] || ![store lockedForApplication:identifier])
        return SHDWCleanupError(9, @"Fingerprint verification did not pass.", @"fingerprint", YES);
    return nil;
}

- (NSError *)verifyCleanup:(SHDWCleanupRun *)pending {
    NSString *selection = [pending.steps componentsJoinedByString:@","];
    NSError *error = nil;
    if (!pending.finalized && [pending.steps containsObject:@"files"]) {
        [self invokeHelper:@[@"finalize", self.bundleIdentifier, pending.token, selection] error:&error];
        if (error) return error;
        pending.finalized = YES;
    }
    NSDictionary *result = [self invokeHelper:@[@"recheck", self.bundleIdentifier, pending.token, selection] error:&error];
    if (error) return error;
    if (![result[@"recheckVerified"] boolValue])
        return SHDWCleanupError(8, @"Cleanup verification did not pass.", @"recheck", pending.mutated);
    return nil;
}

- (NSError *)runDataSteps:(SHDWCleanupRun *)run progress:(SHDWCleanupProgress)update {
    NSString *identifier = self.bundleIdentifier;
    NSError *error = nil;
    NSDictionary *plan = [self invokeHelper:@[@"inspect", identifier] error:&error];
    if (error) return error;
    if (![plan[@"token"] isKindOfClass:NSString.class] || ![plan[@"token"] length])
        return SHDWCleanupError(5, @"Unable to verify the selected application.", nil, NO);
    run.token = plan[@"token"];
    [self invokeHelper:@[@"prepare", identifier, run.token, [run.steps componentsJoinedByString:@","]] error:&error];
    if (error) return error;
    for (NSString *step in run.steps) {
        if ([step isEqual:@"fingerprint"]) continue;
        run.activeStep = step;
        update(step, @"running", nil);
        NSDictionary *result = [self invokeHelper:@[@"run", identifier, run.token, step] error:&error];
        if (error) return error;
        run.mutated |= !result[@"mutated"] || [result[@"mutated"] boolValue];
        update(step, @"completed", nil);
    }
    return nil;
}

- (NSError *)performCleanup:(SHDWCleanupRun *)run progress:(SHDWCleanupProgress)update {
    NSString *identifier = self.bundleIdentifier;
    SHDWFingerprintStore *store = SHDWFingerprintStore.sharedStore;
    if (![store.registeredBundleIdentifiers containsObject:identifier])
        return SHDWCleanupError(3, @"Application is not registered.", nil, run.mutated);

    BOOL refresh = [run.steps containsObject:@"fingerprint"];
    NSDictionary *gps = nil;
    NSError *error = nil;
    if (refresh) {
        run.activeStep = @"fingerprint";
        if (![store enabledForApplication:identifier])
            return SHDWCleanupError(4, @"Enable the fingerprint, or deselect Refresh fingerprint.", run.activeStep, run.mutated);
        gps = [store prepareGPSForApplication:identifier error:&error];
        if (!gps) return error ?: SHDWCleanupError(6, @"Could not prepare the GPS fingerprint.", run.activeStep, run.mutated);
    }

    run.activeStep = run.steps.firstObject;
    if (run == self.pendingVerification) {
        for (NSString *step in run.steps)
            if (![step isEqual:@"fingerprint"]) update(step, @"completed", nil);
    } else {
        run.profile = [store profileForBundleIdentifier:identifier];
        error = [self runDataSteps:run progress:update];
        if (error) return error;
        self.pendingVerification = run;
    }

    run.activeStep = @"recheck";
    update(run.activeStep, @"running", nil);
    error = [self verifyCleanup:run];
    if (error) {
        if ([error.userInfo[@"remainingSteps"] count] || [error.userInfo[@"errorCode"] isEqual:@"invalid_session"])
            self.pendingVerification = nil;
        return error;
    }
    NSDictionary *current = [store profileForBundleIdentifier:identifier];
    if (current != run.profile && ![current isEqual:run.profile]) {
        self.pendingVerification = nil;
        return SHDWCleanupError(9, @"Fingerprint verification did not pass.", run.activeStep, run.mutated);
    }
    if (refresh) {
        run.activeStep = @"fingerprint";
        update(run.activeStep, @"running", nil);
        error = [self refreshProfile:store gps:gps original:run.profile];
        if (error) return error;
        update(run.activeStep, @"completed", nil);
    }
    self.pendingVerification = nil;
    update(@"recheck", @"completed", nil);
    return nil;
}

- (void)startWithSteps:(NSArray<NSString *> *)steps progress:(SHDWCleanupProgress)progress completion:(void (^)(BOOL, NSError *))completion {
    NSError *busyError = nil;
    if (![SHDWOperationCoordinator beginOperation:&busyError]) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, busyError); });
        return;
    }
    self.running = YES;
    NSArray *requested = [steps copy];
    SHDWCleanupProgress update = ^(NSString *step, NSString *state, NSString *message) {
        dispatch_sync(dispatch_get_main_queue(), ^{ progress(step, state, message); });
    };
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray *order = SHDWCleanupOrder();
        NSMutableArray *ordered = [NSMutableArray new];
        for (NSString *step in order) if ([requested containsObject:step]) [ordered addObject:step];
        if (![self.pendingVerification.steps isEqual:ordered]) self.pendingVerification = nil;
        SHDWCleanupRun *run = self.pendingVerification ?: [SHDWCleanupRun new];
        run.steps = ordered;
        run.activeStep = ordered.firstObject;
        NSError *error = nil;
        @try {
            if (!self.bundleIdentifier.length || !ordered.count || requested.count != ordered.count) {
                error = SHDWCleanupError(2, @"Select at least one cleanup item.", nil, NO);
            } else {
                for (NSString *step in order) update(step, [ordered containsObject:step] ? @"pending" : @"skipped", nil);
                update(@"recheck", @"pending", nil);
                error = [self performCleanup:run progress:update];
            }
        } @catch (NSException *exception) {
            error = SHDWCleanupError(7, @"Unable to complete cleanup.", run.activeStep, run.mutated);
        }
        if (error) {
            if (run.mutated && ![error.userInfo[@"stateMayBePartial"] boolValue]) {
                NSMutableDictionary *info = [error.userInfo mutableCopy];
                info[@"stateMayBePartial"] = @YES;
                error = [NSError errorWithDomain:error.domain code:error.code userInfo:info];
            }
            NSString *step = error.userInfo[@"step"];
            if (!step.length) step = run.activeStep;
            if (run == self.pendingVerification || ![step isEqual:run.activeStep]) update(@"recheck", @"pending", nil);
            if (step) update(step, @"failed", error.localizedDescription);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.running = NO;
            [SHDWOperationCoordinator endOperation];
            completion(error == nil, error);
        });
    });
}
@end
