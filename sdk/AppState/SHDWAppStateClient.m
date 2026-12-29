#import "SHDWAppStateClient.h"
#include <spawn.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <stdio.h>
#include <poll.h>
#include <fcntl.h>
#include <signal.h>
#include <unistd.h>
#include <errno.h>
#include <math.h>

static const NSUInteger MaximumFrame = 8 * 1024 * 1024;
static NSError *UnknownError(NSError *error) {
    NSMutableDictionary *info = [error.userInfo mutableCopy]; info[@"outcomeUnknown"] = @YES; info[@"errorCode"]=@"outcome_unknown";
    return [NSError errorWithDomain:error.domain code:error.code userInfo:info];
}
static NSError *BackupError(NSInteger code, NSString *message, BOOL partial) {
    return [NSError errorWithDomain:@"me.jjolano.shadow.backup" code:code userInfo:@{NSLocalizedDescriptionKey:message, @"stateMayBePartial":@(partial),@"errorCode":code==1?@"shadow_unavailable":code==2?@"invalid_request":@"operation_failed"}];
}
static BOOL ResultFlag(id value) {
    return value && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
}

// Comparisons boxed by the catalog may be NSNumber 0/1 instead of CFBoolean.
static BOOL CatalogFlag(id value) {
    return [value isKindOfClass:NSNumber.class] && ([value isEqual:@0] || [value isEqual:@1]);
}

static BOOL ResultCount(id value) {
    return [value isKindOfClass:NSNumber.class] && !ResultFlag(value) &&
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
               ResultFlag(r[@"deleteLocked"]) && [r[@"deleteLocked"] isEqual:request[@"deleteLocked"]];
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
        return ResultFlag(r[@"available"]) && ResultFlag(r[@"enabled"]) && ResultFlag(r[@"locked"]);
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
    struct stat info;
    if (!path.length || lstat(path.fileSystemRepresentation, &info) || !S_ISREG(info.st_mode) || info.st_uid != 0 || (info.st_mode & 022) || !(info.st_mode & S_ISUID) || info.st_nlink != 1) {
        if (error) *error = BackupError(1, @"The backup helper is unavailable. Reinstall Shadow.", NO);
        return NO;
    }
    return YES;
}
- (id)invokeAction:(NSString *)action bundleIdentifier:(NSString *)bundleIdentifier request:(NSDictionary *)request progress:(SHDWAppStateClientProgress)progress error:(NSError **)error {
    if (error) *error = nil;
    BOOL external = [@[@"capabilities", @"externalActiveFingerprint", @"externalBackupOverview", @"externalCatalog", @"externalQueryCatalog", @"externalBackupDetail", @"externalEdit", @"exportState", @"importState", @"externalDelete", @"externalVerify", @"externalClaim", @"externalRelease", @"externalOwnership", @"cookieGet", @"cookieSet"] containsObject:action];
    NSArray *allowed = @[@"catalog", @"queryCatalog", @"backup", @"backupAndReset",@"discardAndReset", @"restore", @"edit", @"editBusiness", @"setDeleteLocked", @"delete", @"recheck", @"capabilities", @"externalActiveFingerprint", @"externalBackupOverview", @"externalCatalog", @"externalQueryCatalog", @"externalBackupDetail", @"externalEdit", @"exportState", @"importState", @"externalDelete", @"externalVerify", @"externalClaim", @"externalRelease", @"externalOwnership", @"cookieGet", @"cookieSet"];
    if (![allowed containsObject:action] || ![bundleIdentifier isKindOfClass:NSString.class] || !bundleIdentifier.length ||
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
    NSUInteger frameLimit = external ? 130 * 1024 * 1024 : MaximumFrame;
    BOOL useInput = [@[@"importState", @"cookieGet", @"cookieSet"] containsObject:action];
    NSString *path = [self helperPath];
    if (![self validateHelperAtPath:path error:error]) return nil;
    if (![NSPropertyListSerialization propertyList:request isValidForFormat:NSPropertyListBinaryFormat_v1_0]) {
        if (error) *error = BackupError(2, @"Invalid backup request.", NO); return nil;
    }
    NSData *encoded = [NSPropertyListSerialization dataWithPropertyList:request format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
    if (!encoded || encoded.length > (useInput ? 96 * 1024 * 1024 : 8192)) { if (error && !*error) *error = BackupError(2, @"Invalid backup request.", NO); return nil; }
    FILE *input = NULL;
    if (useInput) {
        input = tmpfile();
        if (!input || fchmod(fileno(input), 0600) || fcntl(fileno(input), F_SETFD, FD_CLOEXEC) ||
            fwrite(encoded.bytes, 1, encoded.length, input) != encoded.length || fflush(input) || fseek(input, 0, SEEK_SET)) {
            if (input) fclose(input);
            if (error) *error = BackupError(3, @"Unable to prepare backup request.", NO); return nil;
        }
    }
    NSArray *strings = @[path, @"state", bundleIdentifier, action, useInput ? @"-" : [encoded base64EncodedStringWithOptions:0]];
    char *argv[6] = {0}; for (NSUInteger i = 0; i < strings.count; i++) argv[i] = (char *)[strings[i] UTF8String];
    char *environment[] = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "HOME=/var/mobile", "LANG=C", NULL};
    int channel[2]; if (pipe(channel)) { if (input) fclose(input); if (error) *error = BackupError(3, @"Unable to start backup operation.", NO); return nil; }
    fcntl(channel[0], F_SETFD, FD_CLOEXEC); fcntl(channel[1], F_SETFD, FD_CLOEXEC);
    posix_spawn_file_actions_t actions; posix_spawnattr_t attributes;
    int setup = posix_spawn_file_actions_init(&actions); BOOL actionsReady = setup == 0, attributesReady = NO;
    if (!setup) setup = posix_spawn_file_actions_adddup2(&actions, channel[1], STDOUT_FILENO);
    if (!setup) setup = posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    if (!setup) setup = input ? posix_spawn_file_actions_adddup2(&actions, fileno(input), STDIN_FILENO) : posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    if (!setup) setup = posix_spawn_file_actions_addclose(&actions, channel[0]);
    if (!setup) setup = posix_spawn_file_actions_addclose(&actions, channel[1]);
    if (!setup) { setup = posix_spawnattr_init(&attributes); attributesReady = setup == 0; }
    if (!setup) setup = posix_spawnattr_setpgroup(&attributes, 0);
    if (!setup) setup = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETPGROUP);
    pid_t child = -1;
    int spawned = setup ?: posix_spawn(&child, path.fileSystemRepresentation, &actions, &attributes, argv, environment);
    if (attributesReady) posix_spawnattr_destroy(&attributes);
    if (actionsReady) posix_spawn_file_actions_destroy(&actions);
    close(channel[1]);
    if (input) fclose(input);
    if (spawned) { close(channel[0]); if (error) *error = BackupError(3, @"Unable to start backup operation.", NO); return nil; }
    int flags = fcntl(channel[0], F_GETFL); BOOL invalid = flags < 0 || fcntl(channel[0], F_SETFL, flags | O_NONBLOCK) != 0;
    BOOL ended = NO, exited = NO; int status = 0; NSDictionary *terminal = nil;
    NSMutableData *buffer = [NSMutableData new];
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + self.timeout;
    NSUInteger scanned = 0;
    while (!invalid && (!ended || !exited)) {
        @autoreleasepool {
            if (NSProcessInfo.processInfo.systemUptime >= deadline) { invalid = YES; break; }
            struct pollfd item = {channel[0], POLLIN | POLLHUP, 0};
            int ready = poll(&item, 1, 50);
            if (ready < 0 && errno != EINTR) { invalid = YES; break; }
            if (ready > 0 && !ended) {
                if (item.revents & (POLLERR | POLLNVAL)) { invalid = YES; break; }
                char bytes[8192]; ssize_t count;
                while ((count = read(channel[0], bytes, sizeof(bytes))) > 0) {
                    if (NSProcessInfo.processInfo.systemUptime >= deadline) { invalid = YES; break; }
                    if ((NSUInteger)count > frameLimit - MIN(buffer.length, frameLimit)) { invalid = YES; break; }
                    [buffer appendBytes:bytes length:(NSUInteger)count];
                    while (scanned < buffer.length) {
                        @autoreleasepool {
                            const unsigned char *raw = buffer.bytes;
                            const unsigned char *newline = memchr(raw + scanned, '\n', buffer.length - scanned);
                            if (!newline) { scanned = buffer.length; break; }
                            scanned = 0;
                            NSUInteger length = (NSUInteger)(newline - raw);
                            if (!length || length > frameLimit || terminal) { invalid = YES; break; }
                            NSData *line = [buffer subdataWithRange:NSMakeRange(0, length)];
                            [buffer replaceBytesInRange:NSMakeRange(0, length + 1) withBytes:NULL length:0];
                            id frame = [NSJSONSerialization JSONObjectWithData:line options:0 error:NULL];
                            if (![frame isKindOfClass:NSDictionary.class]) { invalid = YES; break; }
                            if ([frame[@"event"] isEqual:@"progress"]) {
                                NSDictionary *event = frame[@"progress"];
                                if (![event isKindOfClass:NSDictionary.class] || event.count > 16) { invalid = YES; break; }
                                if (progress) progress(event);
                            } else if ([frame[@"ok"] isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)frame[@"ok"]) == CFBooleanGetTypeID()) terminal = frame;
                            else { invalid = YES; break; }
                        }
                    }
                    if (invalid || buffer.length > frameLimit) { invalid = YES; break; }
                }
                if (count == 0) ended = YES;
                else if (count < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) invalid = YES;
            }
            if (!exited) {
                pid_t result = waitpid(child, &status, WNOHANG);
                if (result == child) exited = YES;
                else if (result < 0 && errno != EINTR) invalid = YES;
            }
        }
    }
    close(channel[0]);
    if (invalid || !exited) { kill(-child, SIGKILL); kill(child, SIGKILL); }
    if (!exited) while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
    BOOL partial = [@[@"restore",@"backupAndReset",@"discardAndReset"] containsObject:action];
    BOOL mutating=[@[@"cookieSet", @"backup",@"backupAndReset",@"discardAndReset",@"restore",@"edit",@"editBusiness", @"setDeleteLocked",@"delete",@"externalEdit",@"externalDelete",@"importState",@"externalClaim",@"externalRelease"] containsObject:action];
    if (invalid || buffer.length || !terminal) {
        if (error) { *error = BackupError(4, @"The backup operation was interrupted. Check its status before trying again.", partial); if (mutating) *error = UnknownError(*error); }
        return nil;
    }
    if (![terminal[@"ok"] boolValue] || !WIFEXITED(status) || WEXITSTATUS(status)) {
        NSString *message = [terminal[@"error"] isKindOfClass:NSString.class] ? terminal[@"error"] : @"Unable to complete backup operation.";
        BOOL uncertainRestore = partial && ([terminal[@"ok"] boolValue] || !WIFEXITED(status));
        if (error) {
            NSError *failure = BackupError(5, message, uncertainRestore || [terminal[@"partial"] boolValue] || [terminal[@"stateMayBePartial"] boolValue]);
            NSMutableDictionary *info = [failure.userInfo mutableCopy];
            NSDictionary *details = [terminal[@"details"] isKindOfClass:NSDictionary.class] ? terminal[@"details"] : @{};
            info[@"helperDetails"] = details;
            info[@"partial"]=@([terminal[@"partial"]boolValue]);
            for(NSString *key in @[@"errorCode",@"sourceDomain",@"backupIDFV",@"step"])if([terminal[key] isKindOfClass:NSString.class])info[key]=terminal[key];
            for(NSString *key in @[@"sourceCode",@"posixCode"])if([terminal[key] isKindOfClass:NSNumber.class])info[key]=terminal[key];
            if([info[@"sourceDomain"] isKindOfClass:NSString.class]&&[info[@"sourceCode"] isKindOfClass:NSNumber.class]){
                NSMutableDictionary *sourceInfo=[@{NSLocalizedDescriptionKey:message} mutableCopy];
                if(info[@"posixCode"])sourceInfo[NSUnderlyingErrorKey]=[NSError errorWithDomain:NSPOSIXErrorDomain code:[info[@"posixCode"]integerValue] userInfo:nil];
                info[NSUnderlyingErrorKey]=[NSError errorWithDomain:info[@"sourceDomain"] code:[info[@"sourceCode"]integerValue] userInfo:sourceInfo];
            }
            info[NSLocalizedDescriptionKey] = message;
            *error = [NSError errorWithDomain:failure.domain code:failure.code userInfo:info];
            if ([terminal[@"outcomeUnknown"] boolValue] || (mutating && ([terminal[@"ok"] boolValue] || !WIFEXITED(status)))) *error = UnknownError(*error);
        }
        return nil;
    }
    NSString *payload = terminal[@"result"];
    NSData *data = [payload isKindOfClass:NSString.class] ? [[NSData alloc] initWithBase64EncodedString:payload options:0] : nil;
    id result = data ? [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL] : nil;
    if (!ValidResult(action, bundleIdentifier, request, result)) {
        if (error) { *error = BackupError(6, @"The backup helper returned an invalid result.", partial); if (mutating) *error = UnknownError(*error); }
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
