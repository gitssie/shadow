#import "SHDWAppStateClient.h"
#include <math.h>
#import "SHDWAppStateActions.h"
#import "SHDWHelperTransport.inc"

static const NSUInteger MaximumFrame = 8 * 1024 * 1024;
static NSError *BackupError(NSInteger code, NSString *message, BOOL partial) {
    return [NSError errorWithDomain:@"me.jjolano.shadow.backup" code:code userInfo:@{NSLocalizedDescriptionKey:message, @"stateMayBePartial":@(partial),@"errorCode":code==1?@"shadow_unavailable":code==2?@"invalid_request":@"operation_failed"}];
}
// Comparisons boxed by the catalog may be NSNumber 0/1 instead of CFBoolean.
static BOOL CatalogFlag(id value) {
    return [value isKindOfClass:NSNumber.class] && ([value isEqual:@0] || [value isEqual:@1]);
}

static BOOL ResultCount(id value) {
    return [value isKindOfClass:NSNumber.class] && !SHDWStateBoolean(value) &&
           [value isEqual:@([value unsignedLongLongValue])];
}

static NSUUID *ResultID(id value) {
    return [value isKindOfClass:NSString.class] ? [[NSUUID alloc] initWithUUIDString:value] : nil;
}

static BOOL ValidCatalogItems(id items) {
    if (![items isKindOfClass:NSArray.class]) return NO;
    for (id item in items)
        if (![item isKindOfClass:NSDictionary.class] || !ResultID(item[@"idfv"])) return NO;
    return YES;
}

static BOOL ValidResult(NSString *action, NSString *bundle, NSDictionary *request, id result) {
    if ([action isEqual:@"catalog"] && ![request[@"includeCurrentIDFV"] isEqual:@YES])
        return ValidCatalogItems(result);
    if (![result isKindOfClass:NSDictionary.class]) return NO;
    NSDictionary *r = result;
    if ([action isEqual:@"backup"])
        return ResultID(r[@"idfv"]) && [r[@"title"] isKindOfClass:NSString.class] && ResultCount(r[@"size"]);
    if ([action isEqual:@"restore"])
        return [ResultID(r[@"idfv"]) isEqual:ResultID(request[@"idfv"])] &&
               r[@"restored"] == (__bridge id)kCFBooleanTrue && r[@"locked"] == (__bridge id)kCFBooleanTrue;
    if ([action isEqual:@"backupAndReset"] || [action isEqual:@"discardAndReset"]) {
        NSUUID *previous = ResultID(r[@"previous_idfv"]), *current = ResultID(r[@"current_idfv"]);
        if (![previous isEqual:ResultID(request[@"idfv"])] || !current || [previous isEqual:current] ||
            r[@"reset"] != (__bridge id)kCFBooleanTrue || r[@"verified"] != (__bridge id)kCFBooleanTrue) return NO;
        if ([action isEqual:@"discardAndReset"])
            return r[@"backup_created"] == (__bridge id)kCFBooleanFalse && !r[@"backup_id"];
        return [previous isEqual:ResultID(r[@"idfv"])] &&
               [r[@"backup_id"] isEqual:[@"snapshot:" stringByAppendingString:previous.UUIDString]];
    }
    if ([action isEqual:@"externalDelete"] || [action isEqual:@"delete"])
        return r[@"deleted"] == (__bridge id)kCFBooleanTrue && [ResultID(r[@"idfv"]) isEqual:ResultID(request[@"idfv"])];
    if ([action isEqual:@"externalVerify"] || [action isEqual:@"recheck"]) return r[@"verified"] == (__bridge id)kCFBooleanTrue;
    if ([action isEqual:@"externalEdit"] || [action isEqual:@"edit"] || [action isEqual:@"editBusiness"])
        return r[@"edited"] == (__bridge id)kCFBooleanTrue;
    if ([action isEqual:@"setDeleteLocked"])
        return [ResultID(r[@"idfv"]) isEqual:ResultID(request[@"idfv"])] &&
               SHDWStateBoolean(r[@"deleteLocked"]) && [r[@"deleteLocked"] isEqual:request[@"deleteLocked"]];
    if ([action isEqual:@"externalClaim"] || [action isEqual:@"externalRelease"] || [action isEqual:@"externalOwnership"]) {
        if (![ResultID(r[@"idfv"]) isEqual:ResultID(request[@"idfv"])]) return NO;
        if ([action isEqual:@"externalClaim"]) return [r[@"owner"] isEqual:@"rv"];
        if ([action isEqual:@"externalRelease"]) return [r[@"owner"] isEqual:@"phone"];
        return [@[@"phone", @"rv"] containsObject:r[@"owner"]];
    }
    if ([action isEqual:@"importState"]) return r[@"imported"] == (__bridge id)kCFBooleanTrue;
    if ([action isEqual:@"exportState"])
        return [r[@"data"] isKindOfClass:NSData.class] && [r[@"manifestSHA"] isKindOfClass:NSString.class] &&
               [r[@"stateSHA"] isKindOfClass:NSString.class] && [r[@"dataSHA"] isKindOfClass:NSString.class];
    if ([action isEqual:@"capabilities"])
        return ResultCount(r[@"apiVersion"]) && [r[@"format"] isKindOfClass:NSString.class] &&
               [r[@"operations"] isKindOfClass:NSArray.class];
    if ([action isEqual:@"externalBackupOverview"])
        return [r[@"bundle_id"] isEqual:bundle] && [r[@"format"] isEqual:@"ShadowBackupOverview1"] &&
               ResultCount(r[@"backup_count"]) && ResultCount(r[@"phone_count"]) && ResultCount(r[@"rv_count"]) &&
               ResultCount(r[@"total_size_bytes"]) && [r[@"latest_backup_at"] isKindOfClass:NSString.class];
    if ([action isEqual:@"externalBackupDetail"]) {
        NSDictionary *entry=r[@"backup"];
        return [r[@"bundle_id"] isEqual:bundle] && [entry isKindOfClass:NSDictionary.class] &&
            [ResultID(entry[@"idfv"]) isEqual:ResultID(request[@"idfv"])] &&
            (!entry[@"Fingerprint_Data"] || [entry[@"Fingerprint_Data"] isKindOfClass:NSData.class]);
    }
    if ([action isEqual:@"externalQueryCatalog"]) {
        if (![r[@"bundle_id"] isEqual:bundle] || !ValidCatalogItems(r[@"backups"]) ||
            !([r[@"current_idfv"] isEqual:@""] || ResultID(r[@"current_idfv"])) ||
            !ResultCount(r[@"total"]) || !ResultCount(r[@"next_offset"]) || !CatalogFlag(r[@"has_more"]) || !CatalogFlag(r[@"restore_pending"])) return NO;
        for (NSDictionary *entry in r[@"backups"]) if (entry[@"Fingerprint_Data"]) return NO;
        for (NSString *key in @[@"current_snapshot", @"recovery_snapshot"]) {
            NSDictionary *entry=r[key]; if (![entry isKindOfClass:NSDictionary.class] || entry[@"Fingerprint_Data"] ||
                (entry.count && !ResultID(entry[@"idfv"]))) return NO;
        }
        NSDictionary *current=r[@"current_snapshot"];
        if (current.count && ![ResultID(current[@"idfv"]) isEqual:ResultID(r[@"current_idfv"])]) return NO;
        return YES;
    }
    if ([action isEqual:@"externalCatalog"] || [action isEqual:@"externalActiveFingerprint"]) {
        if (![r[@"bundle_id"] isEqual:bundle] || !([r[@"current_idfv"] isEqual:@""] || ResultID(r[@"current_idfv"]))) return NO;
        if ([action isEqual:@"externalCatalog"]) return ValidCatalogItems(r[@"backups"]);
        return SHDWStateBoolean(r[@"available"]) && SHDWStateBoolean(r[@"enabled"]) && SHDWStateBoolean(r[@"locked"]);
    }
    if ([action isEqual:@"catalog"] || [action isEqual:@"queryCatalog"]) {
        if (!ValidCatalogItems(r[@"items"]) || !([r[@"currentIDFV"] isEqual:@""] || ResultID(r[@"currentIDFV"]))) return NO;
        if ([action isEqual:@"catalog"]) return YES;
        NSDictionary *snapshot = r[@"currentSnapshot"];
        if (![snapshot isKindOfClass:NSDictionary.class] ||
            (snapshot.count && ![ResultID(snapshot[@"idfv"]) isEqual:ResultID(r[@"currentIDFV"])])) return NO;
        return ResultCount(r[@"total"]) &&
               ResultCount(r[@"nextOffset"]) && CatalogFlag(r[@"hasMore"]) && CatalogFlag(r[@"restorePending"]);
    }
    if ([action isEqual:@"cookieGet"] || [action isEqual:@"cookieSet"])
        return [r[@"cookies"] isKindOfClass:NSArray.class] && [r[@"cookieString"] isKindOfClass:NSString.class];
    return NO;
}

@interface SHDWAppStateClient ()
@property(nonatomic, copy) NSString *helperPath;
- (BOOL)validateHelperAtPath:(NSString *)path error:(NSError **)error;
@end
@interface SHDWAppStateCookieJar ()
@property(nonatomic, strong) SHDWAppStateClient *client;
@property(nonatomic, copy) NSString *bundleIdentifier;
@property(nonatomic, copy) NSString *idfv;
@end
@implementation SHDWAppStateClient
- (SHDWAppStateCookieJar *)cookieJarForBundleIdentifier:(NSString *)bundleIdentifier idfv:(NSString *)idfv {
    SHDWAppStateCookieJar *jar = [SHDWAppStateCookieJar new];
    jar.client = self;
    jar.requester = @"phone";
    jar.bundleIdentifier = bundleIdentifier;
    jar.idfv = idfv;
    return jar;
}
- (instancetype)initWithHelperPath:(NSString *)helperPath {
    if ((self = [super init])) { _helperPath = [helperPath copy]; _timeout = 30 * 60; }
    return self;
}
- (BOOL)validateHelperAtPath:(NSString *)path error:(NSError **)error {
    if (!SHDWHelperAvailable(path)) {
        if (error) *error = BackupError(1, @"The backup helper is unavailable. Reinstall Shadow.", NO);
        return NO;
    }
    return YES;
}
- (id)invokeAction:(NSString *)action bundleIdentifier:(NSString *)bundleIdentifier request:(NSDictionary *)request progress:(SHDWAppStateClientProgress)progress error:(NSError **)error {
    if (error) *error = nil;
    SHDWActionFlags flags = SHDWActionOptions(action);
    if (!flags || ![bundleIdentifier isKindOfClass:NSString.class] || !bundleIdentifier.length ||
        [bundleIdentifier rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-"] invertedSet]].location != NSNotFound ||
        ![request isKindOfClass:NSDictionary.class] || !isfinite(self.timeout) || self.timeout <= 0) {
        if (error) *error = BackupError(2, @"Invalid backup request.", NO); return nil;
    }
    if([action isEqual:@"queryCatalog"] || [action isEqual:@"externalQueryCatalog"]) {
        NSString *reason=SHDWAppStateCatalogQueryError(request);
        if ([action isEqual:@"externalQueryCatalog"] && request[@"refresh"]) reason=@"Unknown backup query option.";
        if(reason){if(error)*error=BackupError(2,reason,NO);return nil;}
    }
    if ([action isEqual:@"editBusiness"]) {
        NSString *reason = SHDWAppStateBusinessError(request[@"business"]);
        for (id key in request)
            if (![@[@"idfv", @"business"] containsObject:key]) reason = @"Unknown backup business option.";
        if (![[NSUUID alloc] initWithUUIDString:[request[@"idfv"] isKindOfClass:NSString.class] ? request[@"idfv"] : @""])
            reason = @"Invalid snapshot identity.";
        if (reason) { if (error) *error = BackupError(2, reason, NO); return nil; }
    }
    if ([action isEqual:@"externalBackupDetail"] && (request.count != 1 ||
        ![[NSUUID alloc] initWithUUIDString:[request[@"idfv"] isKindOfClass:NSString.class] ? request[@"idfv"] : @""])) {
        if (error) *error = BackupError(2, @"Invalid backup identity.", NO); return nil;
    }
    BOOL useInput = (flags & SHDWActionUsesInput) != 0;
    NSString *path = [self helperPath];
    if (![self validateHelperAtPath:path error:error]) return nil;
    if (![NSPropertyListSerialization propertyList:request isValidForFormat:NSPropertyListBinaryFormat_v1_0]) {
        if (error) *error = BackupError(2, @"Invalid backup request.", NO); return nil;
    }
    NSData *encoded = [NSPropertyListSerialization dataWithPropertyList:request format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
    if (!encoded || encoded.length > (useInput ? 96 * 1024 * 1024 : 8192)) { if (error && !*error) *error = BackupError(2, @"Invalid backup request.", NO); return nil; }
    NSArray *arguments = @[@"state", bundleIdentifier, action, useInput ? @"-" : [encoded base64EncodedStringWithOptions:0]];
    SHDWHelperOptions options = {
        .timeout = self.timeout,
        .frameLimit = (flags & SHDWActionExternal) ? 130 * 1024 * 1024 : MaximumFrame,
        .acceptsProgress = YES,
        .mutating = (flags & SHDWActionWrites) != 0,
        .partialOnInterruption = (flags & SHDWActionMayPartiallyApply) != 0,
    };
    NSError *failure = nil;
    NSDictionary *terminal = SHDWRunHelper(path, arguments, useInput ? encoded : nil, options, progress, &failure);
    if (!terminal) {
        if (error) {
            NSMutableDictionary *info = [failure.userInfo mutableCopy];
            if (failure.code == SHDWHelperInterrupted)
                info[NSLocalizedDescriptionKey] = @"The backup operation was interrupted. Check its status before trying again.";
            else if (failure.code == SHDWHelperStartFailed)
                info[NSLocalizedDescriptionKey] = @"Unable to start backup operation.";
            else if (!info[NSLocalizedDescriptionKey])
                info[NSLocalizedDescriptionKey] = @"Unable to complete backup operation.";
            *error = [NSError errorWithDomain:@"me.jjolano.shadow.backup" code:failure.code userInfo:info];
        }
        return nil;
    }
    NSString *payload = terminal[@"result"];
    NSData *data = [payload isKindOfClass:NSString.class] ? [[NSData alloc] initWithBase64EncodedString:payload options:0] : nil;
    id result = data ? [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL] : nil;
    if (!ValidResult(action, bundleIdentifier, request, result)) {
        if (error) { *error = BackupError(6, @"The backup helper returned an invalid result.", options.partialOnInterruption); if (options.mutating) *error = UnknownError(*error); }
        return nil;
    }
    return result;
}
@end


@implementation SHDWAppStateCookieJar
- (NSDictionary *)invoke:(NSString *)action URL:(NSURL *)url headers:(NSArray *)headers error:(NSError **)error {
    NSMutableDictionary *request = [@{@"idfv":self.idfv, @"url":url.absoluteString ?: @"", @"requester":self.requester} mutableCopy];
    if (headers) request[@"setCookies"] = headers;
    return [self.client invokeAction:action bundleIdentifier:self.bundleIdentifier request:request progress:nil error:error];
}
- (NSArray *)getCookies:(NSURL *)url error:(NSError **)error {
    return [self invoke:@"cookieGet" URL:url headers:nil error:error][@"cookies"];
}
- (NSString *)getCookieString:(NSURL *)url error:(NSError **)error {
    return [self invoke:@"cookieGet" URL:url headers:nil error:error][@"cookieString"];
}
- (BOOL)setCookie:(NSString *)header URL:(NSURL *)url error:(NSError **)error {
    return [self setCookies:@[header] URL:url error:error];
}
- (BOOL)setCookies:(NSArray *)headers URL:(NSURL *)url error:(NSError **)error {
    return [self invoke:@"cookieSet" URL:url headers:headers error:error] != nil;
}
@end
