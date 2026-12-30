#import "BackupService.h"
#import "../../../sdk/AppState/SHDWAppStateActions.h"
#import "OperationCoordinator.h"
#import "Language.h"
#import "OwnershipDiagnostics.h"
#import <Shadow/JBPath.h>
#import "../../../sdk/AppState/SHDWAppStateClient.h"

static NSError *BackupError(NSInteger code, NSString *message, BOOL partial) {
    NSString *key = code == 2 ? @"invalid_request" : code == 7 ? @"busy" : @"operation_failed";
    return [NSError errorWithDomain:@"me.jjolano.shadow.backup" code:code
                          userInfo:@{NSLocalizedDescriptionKey:SHDWLocalizedText(message),
                                     @"errorCode":key, @"stateMayBePartial":@(partial)}];
}
@interface SHDWBackupService ()
@property(nonatomic) NSUInteger metadataReaders;
@property(nonatomic) BOOL exclusiveRunning;
- (NSString *)helperPath;
- (SHDWAppStateClient *)appStateClient;
- (NSTimeInterval)operationTimeout;
@end
@implementation SHDWBackupService
- (instancetype)initWithBundleIdentifier:(NSString *)bundleIdentifier {
    if ((self = [super init])) _bundleIdentifier = [bundleIdentifier copy];
    return self;
}
- (NSString *)helperPath { return JBPath(@"/usr/libexec/shadow-cleaner"); }
- (NSTimeInterval)operationTimeout { return 30 * 60; }
- (SHDWAppStateClient *)appStateClient {
    SHDWAppStateClient *client = [[SHDWAppStateClient alloc] initWithHelperPath:[self helperPath]];
    client.timeout = [self operationTimeout]; return client;
}
- (id)invokeAction:(NSString *)action request:(NSDictionary *)request progress:(SHDWBackupProgress)progress error:(NSError **)error {
    SHDWAppStateClient *client = [self appStateClient];
    id result = [client invokeAction:action bundleIdentifier:self.bundleIdentifier request:request progress:^(NSDictionary *event) {
        if (progress) dispatch_sync(dispatch_get_main_queue(), ^{ progress(event); });
    } error:error];
    if (error && *error) {
        NSMutableDictionary *info = [(*error).userInfo mutableCopy];
        info[NSLocalizedDescriptionKey] = SHDWOwnershipErrorDescription(SHDWLocalizedText((*error).localizedDescription), info[@"helperDetails"] ?: @{});
        *error = [NSError errorWithDomain:(*error).domain code:(*error).code userInfo:info];
    }
    return result;
}
- (void)loadEnvironmentForIDFV:(NSString *)idfv completion:(void (^)(NSDictionary *, NSError *))completion {
    NSDictionary *request = idfv ? @{@"idfv":idfv} : @{};
    [self performAction:@"environmentState" request:request progress:nil completion:completion];
}
- (void)loadCurrentSnapshot:(void (^)(NSDictionary *, NSError *))completion {
    [self loadEnvironmentForIDFV:nil completion:^(NSDictionary *state, NSError *error) {
        completion(state[@"currentSnapshot"], error);
    }];
}
- (void)loadCatalogForSearch:(NSString *)search region:(NSString *)region businessStatus:(NSString *)status
                  orderedFrom:(NSNumber *)from orderedTo:(NSNumber *)to sortByOrderDate:(BOOL)byOrder
                       offset:(NSUInteger)offset refresh:(BOOL)refresh ascending:(BOOL)ascending
                   completion:(void (^)(NSDictionary *, NSError *))completion {
    NSMutableArray<NSString *> *conditions = [NSMutableArray array];
    NSMutableArray *args = [NSMutableArray array];
    if (region) {
        [conditions addObject:@"region = ?"];
        [args addObject:region];
    }
    if (status) {
        BOOL assigned = [status isEqual:SHDWAppStateCatalogBusinessStatusSet];
        [conditions addObject:assigned ? @"businessStatus != ?" : @"businessStatus = ?"];
        [args addObject:assigned ? @"unset" : status];
    }
    if (from) {
        [conditions addObject:@"orderedAt >= ?"];
        [args addObject:from];
    }
    if (to) {
        [conditions addObject:@"orderedAt < ?"];
        [args addObject:to];
    }
    NSString *expression = conditions.count ? [conditions componentsJoinedByString:@" AND "] : nil;
    NSMutableDictionary *query = [SHDWAppStateCatalogQuery(search, expression, expression ? args : nil,
        offset, SHDWAppStateCatalogPageSize, refresh) mutableCopy];
    query[@"dateOrder"] = ascending ? @"asc" : @"desc";
    if (byOrder) query[@"sortBy"] = @"orderedAt";
    [self performAction:@"queryCatalog" request:query progress:nil completion:completion];
}
- (BOOL)running {
    @synchronized (self) { return self.exclusiveRunning || self.metadataReaders > 0; }
}
- (BOOL)beginRequestForFlags:(SHDWActionFlags)flags error:(NSError **)error {
    BOOL metadata = (flags & SHDWActionMetadataQuery) != 0;
    @synchronized (self) {
        if (self.exclusiveRunning || (!metadata && self.metadataReaders)) {
            *error = BackupError(7, @"An operation is already running.", NO);
            return NO;
        }
        if (metadata) self.metadataReaders++;
        else self.exclusiveRunning = YES;
    }
    // The coordinator posts synchronously on the main thread. Reserve first,
    // then notify outside the service lock so observers see the correct state.
    if ((flags & SHDWActionWrites) && ![SHDWOperationCoordinator beginOperation:error]) {
        @synchronized (self) { self.exclusiveRunning = NO; }
        return NO;
    }
    return YES;
}
- (void)endRequestForFlags:(SHDWActionFlags)flags {
    @synchronized (self) {
        if (flags & SHDWActionMetadataQuery) self.metadataReaders--;
        else self.exclusiveRunning = NO;
    }
    if (flags & SHDWActionWrites) [SHDWOperationCoordinator endOperation];
}
- (void)performAction:(NSString *)action request:(NSDictionary *)request progress:(SHDWBackupProgress)progress completion:(SHDWBackupCompletion)completion {
    SHDWActionFlags flags = SHDWActionOptions(action);
    NSError *failure = nil;
    if (!(flags & SHDWActionManager) || !self.bundleIdentifier.length || ![request isKindOfClass:NSDictionary.class])
        failure = BackupError(2, @"Invalid backup request.", NO);
    if (failure || ![self beginRequestForFlags:flags error:&failure]) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, failure); });
        return;
    }
    NSDictionary *copied = [request copy]; NSString *operation = [action copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil; id result = nil;
        @try { result = [self invokeAction:operation request:copied progress:progress error:&error]; }
        @catch (__unused NSException *exception) {
            error = BackupError(8, @"Unable to complete backup operation.", (flags & SHDWActionMayPartiallyApply) != 0);
            if (flags & SHDWActionWrites) {
                NSMutableDictionary *info = [error.userInfo mutableCopy];
                info[@"outcomeUnknown"] = @YES;
                info[@"errorCode"] = @"outcome_unknown";
                error = [NSError errorWithDomain:error.domain code:error.code userInfo:info];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [self endRequestForFlags:flags];
            completion(result, error);
        });
    });
}
@end
