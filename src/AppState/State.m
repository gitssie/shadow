#import "State.h"
#import "Index.h"
#import "Catalog.h"
#import "BackupStatus.h"
#import "DataLayout.h"
#import "DirectoryExchange.h"

#import "../../sdk/AppState/SHDWAppStateCatalogQuery.h"
#import "../Shadow.framework/Headers/Shadow/FingerprintResetBaseline.h"
#include <sys/stat.h>
#include <sys/attr.h>
#include <sys/file.h>
#include <fcntl.h>
#include <unistd.h>
#include <dirent.h>
#include <errno.h>
#include <stdio.h>
#include <math.h>
#include <dlfcn.h>
#include <limits.h>
#import <CommonCrypto/CommonDigest.h>

static BOOL RotationPending(NSDictionary *pending) { return [pending[@"operation"] isEqual:@"directory-rotation"]; }
static BOOL ResetParking(NSDictionary *pending) {
    return RotationPending(pending) &&
        [@[@"reset-parking", @"reset-publishing"] containsObject:pending[@"phase"]];
}
static NSMutableDictionary *ResetRecoveryEntry(NSDictionary *pending) {
    return [@{@"idfv":pending[@"idfv"], @"title":pending[@"title"] ?: pending[@"idfv"],
        @"date":pending[@"date"], @"note":@"", @"owner":@"phone", @"size":@0,
        @"restorePending":@YES, @"recoverySource":@YES, @"resetPending":@YES} mutableCopy];
}
static BOOL StateImportPending(NSDictionary *pending) { return [pending[@"operation"] isEqual:@"state-import"]; }
static NSString *TransferHash(NSData *data);
static NSString *DataPayloadHash(NSDictionary *info, NSError **error) {
    if (info[@"sha256"]) return info[@"sha256"];
    NSData *encoded = [NSJSONSerialization dataWithJSONObject:info options:NSJSONWritingSortedKeys error:error];
    return encoded ? TransferHash(encoded) : nil;
}

NSString *const SHDWAppStateErrorDomain = @"me.jjolano.shadow.app-state";
static NSString *const StateFormat = @"ShadowAppState2";
static NSString *const IdentityPayload = @"identity/state.plist";
static NSString *const KeychainPayload = @"keychain/records.plist";
static NSString *const PreferencesPayload = @"preferences/records.plist";
static NSUInteger const MaximumPlistSize = 64 * 1024 * 1024;
static NSUInteger const MaximumPayloadSize = 16 * 1024 * 1024;
static NSTimeInterval const BackupStopSettleDuration = 2.0;

static BOOL FailCode(NSError **error, NSString *machineCode, NSString *message) {
    if (error) *error = [NSError errorWithDomain:SHDWAppStateErrorDomain code:1 userInfo:@{NSLocalizedDescriptionKey: message,@"errorCode":machineCode}];
    return NO;
}
static BOOL Fail(NSError **error, NSString *message) { return FailCode(error,@"operation_failed",message); }
static BOOL POSIXFail(NSError **error, NSString *message) {
    int saved = errno;
    if (error) *error = [NSError errorWithDomain:SHDWAppStateErrorDomain code:2 userInfo:@{NSLocalizedDescriptionKey: message, @"errorCode":(saved==EACCES||saved==EPERM)?@"permission_denied":saved==ENOENT?@"snapshot_unavailable":@"operation_failed", NSUnderlyingErrorKey:[NSError errorWithDomain:NSPOSIXErrorDomain code:saved userInfo:nil]}];
    return NO;
}
static BOOL Same(id a, id b) { return a == b || [a isEqual:b]; }
static NSString *UUIDValue(id value) {
    if (![value isKindOfClass:NSString.class] || [value length] != 36) return nil;
    return [[NSUUID alloc] initWithUUIDString:value].UUIDString;
}
static BOOL BundleValue(NSString *value) {
    if (![value isKindOfClass:NSString.class] || !value.length || value.length > 255) return NO;
    NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-."] invertedSet];
    if ([value rangeOfCharacterFromSet:invalid].location != NSNotFound) return NO;
    for (NSString *part in [value componentsSeparatedByString:@"."]) if (!part.length) return NO;
    return YES;
}
static BOOL PlainString(id value) { return [value isKindOfClass:NSString.class] && [value length] > 0 && [value length] <= 4096; }

static NSString *AppleRelayAddress(id value) {
    if (![value isKindOfClass:NSString.class] || [value length] > 254) return nil;
    NSString *email = value;
    NSString *pattern = @"\\A[A-Z0-9_%+-]+(?:\\.[A-Z0-9_%+-]+)*@(?:privaterelay\\.appleid|private\\.icloud)\\.com\\z";
    return [email rangeOfString:pattern options:NSRegularExpressionSearch | NSCaseInsensitiveSearch].location != NSNotFound
        ? email : nil;
}

static NSString *AppleRelayEmailFromKeychain(NSArray<NSDictionary *> *records, NSString *bundleID, BOOL *usedAppleSignIn) {
    // The value may be an email, a JWT, or an app-specific wrapper around a JWT.
    static NSRegularExpression *jwt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        jwt = [NSRegularExpression regularExpressionWithPattern:
            @"(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]+\\.(eyJ[A-Za-z0-9_-]+)\\.[A-Za-z0-9_-]+"
            options:0 error:NULL];
    });
    NSMutableSet<NSString *> *relayAddresses = [NSMutableSet new];
    NSMutableSet<NSString *> *tokenAddresses = [NSMutableSet new];
    NSMutableSet<NSString *> *appleUsers = usedAppleSignIn ? [NSMutableSet new] : nil;
    for (id record in records) {
        if (![record isKindOfClass:NSDictionary.class]) continue;
        NSData *bytes = record[@"v_Data"]; // Serialized kSecValueData.
        if (![bytes isKindOfClass:NSData.class] || bytes.length > 64 * 1024) continue;
        NSString *value = [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding];
        if (!value.length) continue;
        NSString *email = AppleRelayAddress(value);
        if (email) {
            [relayAddresses addObject:email];
            continue;
        }
        for (NSTextCheckingResult *match in [jwt matchesInString:value options:0 range:NSMakeRange(0, value.length)]) {
            NSString *base64 = [[value substringWithRange:[match rangeAtIndex:1]]
                stringByReplacingOccurrencesOfString:@"-" withString:@"+"];
            base64 = [base64 stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
            NSUInteger paddedLength = (base64.length + 3) & ~(NSUInteger)3;
            base64 = [base64 stringByPaddingToLength:paddedLength withString:@"=" startingAtIndex:0];
            NSData *data = [[NSData alloc] initWithBase64EncodedString:base64 options:0];
            id claims = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
            if (![claims isKindOfClass:NSDictionary.class] || ![claims[@"iss"] isEqual:@"https://appleid.apple.com"]) continue;
            if (usedAppleSignIn && Same(claims[@"aud"], bundleID) && PlainString(claims[@"sub"]))
                [appleUsers addObject:claims[@"sub"]];
            NSString *tokenEmail = AppleRelayAddress(claims[@"email"]);
            if (tokenEmail) [tokenAddresses addObject:tokenEmail];
        }
    }
    if (usedAppleSignIn) *usedAppleSignIn = appleUsers.count == 1;
    NSSet<NSString *> *addresses = tokenAddresses.count ? tokenAddresses : relayAddresses;
    return addresses.count == 1 ? addresses.anyObject : nil;
}

static BOOL ImportedRelayEmailMatches(NSDictionary *manifest, NSDictionary *payloads, NSError **error) {
    id email = manifest[@"appleRelayEmail"];
    return !email || Same(email, AppleRelayEmailFromKeychain(payloads[@"keychain"], nil, NULL)) ||
        FailCode(error, @"invalid_archive", @"The imported Apple relay email does not match the Keychain backup.");
}

static NSString *ICloudAppleID(id value) {
    if (!PlainString(value) || [value length] > 254 ||
        [value rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location != NSNotFound ||
        [value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound)
        return nil;
    return value;
}

static void SetBackupAppleMetadata(NSMutableDictionary *manifest, NSDictionary *previous,
                                   NSArray<NSDictionary *> *records, id<SHDWAppStateBackend> backend) {
    BOOL firstBackup = !previous;
    BOOL usedAppleSignIn = NO;
    manifest[@"appleRelayEmail"] = AppleRelayEmailFromKeychain(records, manifest[@"bundleID"],
                                                               firstBackup ? &usedAppleSignIn : NULL);
    if (previous) {
        manifest[@"icloudAppleID"] = ICloudAppleID(previous[@"icloudAppleID"]);
    } else if (usedAppleSignIn && [backend respondsToSelector:@selector(currentICloudAppleID)]) {
        manifest[@"icloudAppleID"] = ICloudAppleID([backend currentICloudAppleID]);
    }
}

static BOOL PrivateNode(struct stat info, BOOL directory, uid_t uid, gid_t gid) {
    return (directory ? S_ISDIR(info.st_mode) : (S_ISREG(info.st_mode) && info.st_nlink == 1)) && info.st_uid == uid && info.st_gid == gid && (info.st_mode & 07777) == (directory ? 0700 : 0600);
}
static BOOL SetOwner(int fd, uid_t uid, gid_t gid, NSError **error) {
    struct stat info;
    if (fstat(fd, &info) || ((info.st_uid != uid || info.st_gid != gid) && fchown(fd, uid, gid))) return POSIXFail(error, @"Cannot set backup storage ownership.");
    return YES;
}
static BOOL MakeDirectory(int parent, const char *name, uid_t uid, gid_t gid, BOOL allowExisting, NSError **error) {
    if (mkdirat(parent, name, 0700)) return (allowExisting && errno == EEXIST) || POSIXFail(error, @"Cannot create backup directory.");
    int fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return POSIXFail(error, @"Cannot open new backup directory.");
    BOOL success = SetOwner(fd, uid, gid, error); close(fd); return success;
}
static BOOL LegacyNode(struct stat info, BOOL directory, gid_t gid) {
    return PrivateNode(info, directory, 0, 0) || PrivateNode(info, directory, 0, gid);
}
// Migration walks pinned descriptors, never paths through links. Files are not
// rewritten, preserving archive contents and creation/modification timestamps.
static BOOL MigrateTree(int fd, dev_t device, uid_t uid, gid_t gid, NSError **error) {
    struct stat info;
    if (fstat(fd, &info) || info.st_dev != device || (!LegacyNode(info, YES, gid) && !PrivateNode(info, YES, uid, gid))) return Fail(error, @"Unsafe backup directory during ownership migration.");
    DIR *dir = fdopendir(openat(fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)); if (!dir) return POSIXFail(error, @"Cannot enumerate backup ownership.");
    BOOL success = YES;
    @try {
        for (;;) {
            errno = 0; struct dirent *entry = readdir(dir);
            if (!entry) { if (errno) success = POSIXFail(error, @"Cannot enumerate backup ownership."); break; }
            if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
            struct stat before, opened;
            if (fstatat(fd, entry->d_name, &before, AT_SYMLINK_NOFOLLOW) || before.st_dev != device || (!LegacyNode(before, S_ISDIR(before.st_mode), gid) && !PrivateNode(before, S_ISDIR(before.st_mode), uid, gid))) { success = Fail(error, @"Unsafe backup node during ownership migration."); break; }
            int child = openat(fd, entry->d_name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (S_ISDIR(before.st_mode) ? O_DIRECTORY : 0));
            if (child < 0) { success = POSIXFail(error, @"Cannot open backup ownership node."); break; }
            if (fstat(child, &opened) || opened.st_dev != before.st_dev || opened.st_ino != before.st_ino || (!LegacyNode(opened, S_ISDIR(before.st_mode), gid) && !PrivateNode(opened, S_ISDIR(before.st_mode), uid, gid))) success = Fail(error, @"Backup ownership node changed.");
            else success = S_ISDIR(before.st_mode) ? MigrateTree(child, device, uid, gid, error) : SetOwner(child, uid, gid, error);
            close(child); if (!success) break;
        }
    } @finally { closedir(dir); }
    return success && SetOwner(fd, uid, gid, error);
}
static BOOL MigrateStorage(int fd, uid_t uid, gid_t gid, NSError **error) {
    struct stat root;
    if (fstat(fd, &root)) return POSIXFail(error, @"Cannot inspect backup storage ownership.");
    if (PrivateNode(root, YES, uid, gid)) return YES;
    if (geteuid() != 0 || !LegacyNode(root, YES, gid)) return Fail(error, @"Backup storage has an unexpected owner.");
    if (flock(fd, LOCK_EX | LOCK_NB)) return FailCode(error,@"busy",@"Backup ownership migration is already running.");
    BOOL success = YES; DIR *dir = fdopendir(openat(fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
    if (!dir) { flock(fd, LOCK_UN); return POSIXFail(error, @"Cannot enumerate backup storage."); }
    @try {
        for (;;) {
            errno = 0; struct dirent *entry = readdir(dir);
            if (!entry) { if (errno) success = POSIXFail(error, @"Cannot enumerate backup storage."); break; }
            if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
            NSString *bundle = [[NSString alloc] initWithUTF8String:entry->d_name];
            int child = BundleValue(bundle) ? openat(fd, entry->d_name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) : -1;
            struct stat app, lockInfo;
            if (child < 0 || fstat(child, &app) || app.st_dev != root.st_dev || (!LegacyNode(app, YES, gid) && !PrivateNode(app, YES, uid, gid))) { if (child >= 0) close(child); success = Fail(error, @"Unsafe application backup ownership."); break; }
            int lock = openat(child, ".lock", O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
            if (lock < 0 || fstat(lock, &lockInfo) || (!LegacyNode(lockInfo, NO, gid) && !PrivateNode(lockInfo, NO, uid, gid)) || flock(lock, LOCK_EX | LOCK_NB)) { if (lock >= 0) close(lock); close(child); success = FailCode(error,@"busy",@"Application backup is busy or unsafe during ownership migration."); break; }
            success = MigrateTree(child, root.st_dev, uid, gid, error);
            flock(lock, LOCK_UN); close(lock); close(child); if (!success) break;
        }
        if (success) success = SetOwner(fd, uid, gid, error);
    } @finally { closedir(dir); flock(fd, LOCK_UN); }
    return success;
}
static BOOL Overlaps(NSString *a, NSString *b) { return [a isEqual:b] || [a hasPrefix:[b stringByAppendingString:@"/"]] || [b hasPrefix:[a stringByAppendingString:@"/"]]; }
static BOOL SameNode(struct stat a, struct stat b) { return a.st_dev == b.st_dev && a.st_ino == b.st_ino; }
static id LogicalPreferences(id payload) {
    if (![payload isKindOfClass:NSDictionary.class] || ![payload[@"records"] isKindOfClass:NSArray.class]) return payload;
    NSMutableDictionary *records = [NSMutableDictionary new];
    for (NSDictionary *record in payload[@"records"]) {
        if (![record isKindOfClass:NSDictionary.class] || ![record[@"values"] isKindOfClass:NSDictionary.class] || !record[@"container"] || !record[@"domain"] || !record[@"host"]) return payload;
        if ([record[@"values"] count]) records[@[record[@"container"], record[@"domain"], record[@"host"]]] = record[@"values"];
    }
    return @{@"version":payload[@"version"] ?: @0, @"records":records};
}
static BOOL MetadataName(const char *name) {
    return !strcmp(name, ".com.apple.mobile_container_manager.metadata.plist") || !strcmp(name, ".com.apple.mobile_container_manager.acl.plist");
}
static BOOL EmptyPreferenceArtifact(NSString *root, NSString *relative, struct stat observed) {
    NSArray *parts = [relative componentsSeparatedByString:@"/"];
    if ((parts.count != 3 && parts.count != 4) || ![parts[0] isEqual:@"Library"] || ![parts[1] isEqual:@"Preferences"] || (parts.count == 4 && ![parts[2] isEqual:@"ByHost"]) || ![relative.pathExtension isEqual:@"plist"] || !S_ISREG(observed.st_mode)) return NO;
    int parent = open(root.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC), file = -1;
    if (parent < 0) return NO;
    @try {
        for (NSUInteger i = 0; i + 1 < parts.count; i++) {
            int next = openat(parent, [parts[i] fileSystemRepresentation], O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            if (next < 0) return NO;
            close(parent); parent = next;
        }
        file = openat(parent, [parts.lastObject fileSystemRepresentation], O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
        struct stat before, after;
        if (file < 0 || fstat(file, &before) || !S_ISREG(before.st_mode) || !SameNode(before, observed) || before.st_size <= 0 || (uint64_t)before.st_size > MaximumPlistSize) return NO;
        NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)before.st_size]; NSUInteger offset = 0;
        while (offset < data.length) {
            ssize_t count = read(file, (char *)data.mutableBytes + offset, data.length - offset);
            if (count < 0 && errno == EINTR) continue;
            if (count <= 0) return NO;
            offset += (NSUInteger)count;
        }
        if (fstat(file, &after) || !SameNode(before, after) || before.st_size != after.st_size || before.st_mtimespec.tv_sec != after.st_mtimespec.tv_sec || before.st_mtimespec.tv_nsec != after.st_mtimespec.tv_nsec) return NO;
        id value = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL];
        return [value isKindOfClass:NSDictionary.class] && [value count] == 0;
    } @finally { if (file >= 0) close(file); close(parent); }
}
// Backup accepts partial edits. Missing fields inherit from the previous snapshot.
static NSDictionary *BackupEdits(NSDictionary *metadata, NSError **error) {
    if (!metadata) return @{};
    if (![metadata isKindOfClass:NSDictionary.class]) {
        FailCode(error, @"invalid_request", @"Invalid backup metadata.");
        return nil;
    }
    NSMutableDictionary *edits = [NSMutableDictionary new];
    for (NSString *key in metadata) {
        NSString *text = metadata[key];
        if (![text isKindOfClass:NSString.class]) {
            FailCode(error, @"invalid_request", @"Invalid snapshot name or note.");
            return nil;
        }
        if ([key isEqual:@"title"]) {
            text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (!text.length || text.length > 100) {
                FailCode(error, @"invalid_request", @"Invalid snapshot name or note.");
                return nil;
            }
        } else if (![key isEqual:@"note"] || text.length > 1000) {
            FailCode(error, @"invalid_request", @"Invalid snapshot name or note.");
            return nil;
        }
        edits[key] = [text copy];
    }
    return edits;
}
static NSDictionary *Metadata(id metadata, NSString *fallback, NSError **error) {
    if (!metadata) return @{@"title":[fallback substringToIndex:MIN(fallback.length, (NSUInteger)100)], @"note":@""};
    if (![metadata isKindOfClass:NSDictionary.class] || [metadata count] != 2) {
        FailCode(error, @"invalid_request", @"Invalid snapshot name or note.");
        return nil;
    }
    return BackupEdits(metadata, error);
}
static NSData *Encode(id value, NSError **error) { return [NSPropertyListSerialization dataWithPropertyList:value format:NSPropertyListBinaryFormat_v1_0 options:0 error:error]; }
static id ReadPlistAt(int parent, NSString *name, uid_t uid, gid_t gid, NSError **error) {
    int fd = openat(parent, name.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) { POSIXFail(error, @"Cannot read snapshot metadata."); return nil; }
    id result = nil;
    @try {
        struct stat info;
        if (fstat(fd, &info) || !PrivateNode(info, NO, uid, gid) || info.st_size <= 0 || (uint64_t)info.st_size > MaximumPlistSize) { Fail(error, @"Snapshot metadata is unsafe."); return nil; }
        NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)info.st_size];
        NSUInteger offset = 0;
        while (offset < data.length) { ssize_t count = read(fd, (char *)data.mutableBytes + offset, data.length - offset); if (count < 0 && errno == EINTR) continue; if (count <= 0) { POSIXFail(error, @"Cannot read snapshot metadata."); return nil; } offset += (NSUInteger)count; }
        result = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:error];
    } @finally { close(fd); }
    return result;
}
static BOOL WritePlistDataAt(int parent, NSString *name, NSData *data, NSError **error) {
    if (!data || data.length > MaximumPlistSize) return data ? Fail(error, @"Snapshot metadata is too large.") : NO;
    NSString *temporary = [@".write-" stringByAppendingString:NSUUID.UUID.UUIDString];
    int fd = openat(parent, temporary.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) return POSIXFail(error, @"Cannot write snapshot metadata.");
    BOOL success = NO;
    @try {
        struct stat owner; if (fstat(parent, &owner) || !SetOwner(fd, owner.st_uid, owner.st_gid, error)) return NO;
        NSUInteger offset = 0;
        while (offset < data.length) { ssize_t count = write(fd, (const char *)data.bytes + offset, data.length - offset); if (count < 0 && errno == EINTR) continue; if (count <= 0) return POSIXFail(error, @"Cannot write snapshot metadata."); offset += (NSUInteger)count; }
        if (fsync(fd) || renameat(parent, temporary.fileSystemRepresentation, parent, name.fileSystemRepresentation) || fsync(parent)) return POSIXFail(error, @"Cannot commit snapshot metadata.");
        success = YES;
    } @finally { close(fd); if (!success) unlinkat(parent, temporary.fileSystemRepresentation, 0); }
    return success;
}
static BOOL WritePlistAt(int parent, NSString *name, id value, NSError **error) {
    return WritePlistDataAt(parent, name, Encode(value, error), error);
}
static BOOL RotationMetadataOnly(int fd) {
    struct stat info;
    if (!fstatat(fd, "data", &info, AT_SYMLINK_NOFOLLOW) || errno != ENOENT) return NO;
    return fstatat(fd, "data.tar.zst", &info, AT_SYMLINK_NOFOLLOW) && errno == ENOENT;
}
static BOOL ClearDirectory(int fd, BOOL preserveMetadata, SHDWStateProgress progress, NSError **error);
static BOOL RemoveChild(int parent, const char *name, SHDWStateProgress progress, NSError **error) {
    struct stat info;
    if (fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW)) return POSIXFail(error, @"Cannot inspect stored data.");
    if (progress) progress(@{ @"stage": @"clear" });
    if (!S_ISDIR(info.st_mode)) return unlinkat(parent, name, 0) == 0 || POSIXFail(error, @"Cannot remove stored data.");
    int child = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (child < 0) return POSIXFail(error, @"Cannot open stored data.");
    BOOL success = NO;
    @try {
        struct stat opened, owner;
        if (fstat(child, &opened) || fstat(parent, &owner) || !SameNode(opened, info) || opened.st_dev != owner.st_dev) return Fail(error, @"Stored data changed during cleanup.");
        if (!ClearDirectory(child, NO, progress, error)) return NO;
        if (progress) progress(@{ @"stage": @"clear" });
        success = unlinkat(parent, name, AT_REMOVEDIR) == 0 || POSIXFail(error, @"Cannot remove stored directory.");
    } @finally { close(child); }
    return success;
}
static BOOL VerifyClearedDirectory(int fd, NSError **error) {
    int scan = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (scan < 0) return POSIXFail(error, @"Cannot inspect the cleared application container.");
    DIR *directory = fdopendir(scan);
    if (!directory) { close(scan); return POSIXFail(error, @"Cannot enumerate the cleared application container."); }
    BOOL success = YES;
    @try {
        for (;;) {
            errno = 0; struct dirent *entry = readdir(directory);
            if (!entry) { if (errno) success = POSIXFail(error, @"Cannot finish checking the cleared application container."); break; }
            if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..") || MetadataName(entry->d_name)) continue;
            success = Fail(error, @"Application data reappeared after cleanup; restoration stopped."); break;
        }
    } @finally { closedir(directory); }
    return success;
}

static BOOL ClearDirectory(int fd, BOOL preserveMetadata, SHDWStateProgress progress, NSError **error) {
    DIR *directory = fdopendir(dup(fd)); if (!directory) return POSIXFail(error, @"Cannot enumerate stored data.");
    BOOL success = YES;
    @try {
        for (;;) {
            errno = 0; struct dirent *entry = readdir(directory);
            if (!entry) { if (errno) success = POSIXFail(error, @"Cannot enumerate stored data."); break; }
            if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..") || (preserveMetadata && MetadataName(entry->d_name))) continue;
            if (!RemoveChild(fd, entry->d_name, progress, error)) { success = NO; break; }
        }
    } @finally { closedir(directory); }
    return success;
}


// Call only while holding this application's exclusive operation lock: no
// capture can still be active then. Abandoned captures also include the old
// snapshot left at staging after an atomic replacement whose cleanup failed.
static void CollectAbandonedSnapshots(int parent) {
    struct stat owner;
    if (fstat(parent, &owner)) return;
    DIR *stream = fdopendir(openat(parent, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
    if (!stream) return;
    NSMutableArray *names = [NSMutableArray new]; struct dirent *entry;
    while ((entry = readdir(stream))) {
        NSString *name = [[NSString alloc] initWithUTF8String:entry->d_name];
        NSUInteger prefix = [name hasPrefix:@".capture-"] ? 9 : [name hasPrefix:@".delete-"] ? 8 : 0;
        if (!prefix || !UUIDValue([name substringFromIndex:prefix])) continue;
        struct stat info;
        if (!fstatat(parent, entry->d_name, &info, AT_SYMLINK_NOFOLLOW) &&
            info.st_dev == owner.st_dev && PrivateNode(info, YES, owner.st_uid, owner.st_gid)) [names addObject:name];
    }
    closedir(stream);
    // Failed removals stay named for the next exclusive operation to retry.
    // Collection is best effort and must not invalidate a published snapshot.
    for (NSString *name in names) RemoveChild(parent, name.fileSystemRepresentation, nil, NULL);
    if (names.count) fsync(parent);
}

@interface SHDWStateDirectory : NSObject
@property(nonatomic) int fd;
@property(nonatomic) int snapshots;
@property(nonatomic) int lock;
@property(nonatomic) struct stat info;
@property(nonatomic) struct stat snapshotInfo;
@property(nonatomic, copy) NSString *path;
@property(nonatomic, strong) SHDWAppStateIndex *index;
@property(nonatomic) BOOL indexWasComplete;
@property(nonatomic) BOOL indexCanCommit;
@property(nonatomic) BOOL indexWritesFailed;
@property(nonatomic) BOOL indexMutationStarted;
- (void)releaseLock;
@end
@implementation SHDWStateDirectory
- (instancetype)init { if ((self = [super init])) { _fd = -1; _snapshots = -1; _lock = -1; } return self; }
- (void)releaseLock { if (_lock >= 0) { flock(_lock, LOCK_UN); close(_lock); _lock = -1; } }
- (void)dealloc { [_index close]; if (_snapshots >= 0) close(_snapshots); if (_lock >= 0) { flock(_lock, LOCK_UN); close(_lock); } if (_fd >= 0) close(_fd); }
@end
@interface SHDWAppStateStore ()
@property(nonatomic, copy) NSString *root;
@property(nonatomic) int rootFD;
@property(nonatomic) uid_t ownerUID;
@property(nonatomic) gid_t ownerGID;
@property(nonatomic) struct stat rootInfo;
@property(nonatomic, weak) SHDWStateDirectory *indexOperationDirectory;
@property(nonatomic, strong) id<SHDWAppStateBackend> backend;
@end
static NSArray *RotationIntent(int left, NSString *leftName, int right, NSString *rightName, NSError **error);
static BOOL ApplyRotationIntent(id intent, int left, NSString *leftName, int right, NSString *rightName, NSError **error);
static int RotationOpen(int parent, NSString *name);
static BOOL CookiePath(NSString *path);

// Cookie file work is isolated from live WebKit and always uses a stopped backup.
@interface NSHTTPCookieStorage (SHDWCookieFile)
- (instancetype)_initWithCFHTTPCookieStorage:(CFTypeRef)storage;
- (void)_saveCookies:(dispatch_block_t)completion;
@end


@implementation SHDWAppStateStore
#include "StateIndex.inc"
- (instancetype)initWithRoot:(NSString *)root backend:(id<SHDWAppStateBackend>)backend error:(NSError **)error {
    return [self initWithRoot:root ownerUID:geteuid() ownerGID:getegid() backend:backend error:error];
}
- (instancetype)initWithRoot:(NSString *)root ownerUID:(uid_t)uid ownerGID:(gid_t)gid backend:(id<SHDWAppStateBackend>)backend error:(NSError **)error {
    return [self initWithRoot:root ownerUID:uid ownerGID:gid backend:backend readOnly:NO error:error];
}
- (instancetype)initWithRoot:(NSString *)root ownerUID:(uid_t)uid ownerGID:(gid_t)gid backend:(id<SHDWAppStateBackend>)backend readOnly:(BOOL)readOnly error:(NSError **)error {
    if (!(self = [super init])) return nil; _rootFD = -1;
    if (![root isKindOfClass:NSString.class] || !root.isAbsolutePath || !backend) { Fail(error, @"Invalid backup storage."); return nil; }
    NSString *name = root.lastPathComponent; char *parent = realpath(root.stringByDeletingLastPathComponent.fileSystemRepresentation, NULL);
    if (!parent || !name.length || [name isEqual:@"."] || [name isEqual:@".."]) { if (parent) free(parent); Fail(error, @"Backup storage parent is unavailable."); return nil; }
    NSString *parentPath = @(parent); free(parent);
    int parentFD = open(parentPath.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (parentFD < 0) { POSIXFail(error, @"Cannot open backup storage."); return nil; }
    if (!readOnly && !MakeDirectory(parentFD, name.fileSystemRepresentation, uid, gid, YES, error)) { close(parentFD); POSIXFail(error, @"Cannot create backup storage."); return nil; }
    int fd = openat(parentFD, name.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC); close(parentFD);
    struct stat info;
    if (fd < 0 || (!readOnly && !MigrateStorage(fd, uid, gid, error)) || fstat(fd, &info) || !PrivateNode(info, YES, uid, gid)) { if (fd >= 0) close(fd); Fail(error, @"Backup storage must be a private directory."); return nil; }
    _ownerUID = uid; _ownerGID = gid; _rootFD = fd; _rootInfo = info; _root = [parentPath stringByAppendingPathComponent:name]; _backend = backend;
    return self;
}
- (void)dealloc { if (_rootFD >= 0) close(_rootFD); }
- (BOOL)checkRoot:(NSError **)error {
    struct stat info; return (!lstat(self.root.fileSystemRepresentation, &info) && PrivateNode(info, YES, self.ownerUID, self.ownerGID) && SameNode(info, self.rootInfo)) || Fail(error, @"Backup storage changed.");
}
- (SHDWStateDirectory *)directory:(NSString *)bundle create:(BOOL)create exclusive:(BOOL)exclusive missing:(BOOL *)missing error:(NSError **)error {
    if (missing) *missing = NO;
    if (!BundleValue(bundle) || ![self checkRoot:error]) { if (error && !*error) FailCode(error,@"invalid_request",@"Invalid application identifier."); return nil; }
    SHDWStateDirectory *directory = [SHDWStateDirectory new];
    // Every writer takes the index gate before the application lock. The dirty
    // schema marker survives interruption between source publication and indexing.
    if(exclusive) {
        directory.index=[[SHDWAppStateIndex alloc]initWithRoot:self.root ownerUID:self.ownerUID ownerGID:self.ownerGID error:error];
        if(!directory.index)return nil;
        directory.indexWasComplete=!directory.index.requiresMigration;
        self.indexOperationDirectory=directory;
    }
    struct stat info;
    if (fstatat(self.rootFD, bundle.fileSystemRepresentation, &info, AT_SYMLINK_NOFOLLOW)) {
        if (errno == ENOENT && !create) { if (missing) *missing = YES; return nil; }
        if (!create || errno != ENOENT || !MakeDirectory(self.rootFD, bundle.fileSystemRepresentation, self.ownerUID, self.ownerGID, YES, error)) { POSIXFail(error, @"Cannot open application backup storage."); return nil; }
    }
    directory.path = [self.root stringByAppendingPathComponent:bundle];
    directory.fd = openat(self.rootFD, bundle.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (directory.fd < 0 || fstat(directory.fd, &info) || !PrivateNode(info, YES, self.ownerUID, self.ownerGID)) { Fail(error, @"Application backup storage is unsafe."); return nil; } directory.info = info;
    if (create) {
        int newLock = openat(directory.fd, ".lock", O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (newLock >= 0) { BOOL owned = SetOwner(newLock, self.ownerUID, self.ownerGID, error); close(newLock); if (!owned) return nil; }
        else if (errno != EEXIST) { POSIXFail(error, @"Cannot create backup lock."); return nil; }
    }
    directory.lock = openat(directory.fd, ".lock", O_RDWR | O_NOFOLLOW | O_CLOEXEC);
    if (directory.lock < 0 || fstat(directory.lock, &info) || !PrivateNode(info, NO, self.ownerUID, self.ownerGID)) { Fail(error, @"Application backup lock is unsafe."); return nil; }
    if (flock(directory.lock, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB)) { FailCode(error,@"busy",@"An application state operation is already running."); return nil; }
    if (create && !MakeDirectory(directory.fd, "snapshots", self.ownerUID, self.ownerGID, YES, error)) { POSIXFail(error, @"Cannot create snapshot storage."); return nil; }
    directory.snapshots = openat(directory.fd, "snapshots", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (directory.snapshots < 0 || fstat(directory.snapshots, &info) || !PrivateNode(info, YES, self.ownerUID, self.ownerGID)) { Fail(error, @"Snapshot storage is unsafe."); return nil; } directory.snapshotInfo = info;
    if (exclusive) {
        NSDictionary *journal = [self pending:directory error:error];
        if (!journal || (StateImportPending(journal) &&
            ![self completeStateImport:journal directory:directory error:error])) return nil;
    }
    return directory;
}
- (BOOL)checkDirectory:(SHDWStateDirectory *)directory error:(NSError **)error {
    if (![self checkRoot:error]) return NO;
    struct stat info;
    return (!lstat(directory.path.fileSystemRepresentation, &info) && PrivateNode(info, YES, self.ownerUID, self.ownerGID) && SameNode(info, directory.info) && !fstatat(directory.fd, "snapshots", &info, AT_SYMLINK_NOFOLLOW) && PrivateNode(info, YES, self.ownerUID, self.ownerGID) && SameNode(info, directory.snapshotInfo)) || Fail(error, @"Application backup storage changed.");
}
- (NSDictionary *)pending:(SHDWStateDirectory *)directory error:(NSError **)error {
    struct stat info;
    if (fstatat(directory.fd, "pending.plist", &info, AT_SYMLINK_NOFOLLOW)) { if (errno == ENOENT) return @{}; POSIXFail(error, @"Cannot inspect restoration state."); return nil; }
    id pending = ReadPlistAt(directory.fd, @"pending.plist", self.ownerUID, self.ownerGID, error);
    NSString *idfv = [pending isKindOfClass:NSDictionary.class] ? UUIDValue(pending[@"idfv"]) : nil;
    if (!idfv || !Same(pending[@"idfv"], idfv) || !Same(pending[@"format"], StateFormat) ||
        !Same(pending[@"bundleID"], directory.path.lastPathComponent)) {
        if (error && !*error) Fail(error, @"Restoration state is invalid.");
        return nil;
    }
    if (StateImportPending(pending)) {
        BOOL cookie = CookiePath(pending[@"cookiePath"]) && [pending[@"cookie"] isKindOfClass:NSArray.class];
        BOOL state = [pending[@"state"] isKindOfClass:NSArray.class] && !pending[@"cookiePath"];
        BOOL manifest = [pending[@"manifest"] isKindOfClass:NSArray.class];
        if (UUIDValue(pending[@"transaction"]) && (state || cookie) &&
            (manifest || (cookie && !pending[@"manifest"]))) return pending;
        Fail(error, @"State import journal is invalid.");
        return nil;
    }
    if (RotationPending(pending)) {
        NSString *outgoing = UUIDValue(pending[@"outgoing"]);
        if (outgoing && Same(pending[@"outgoing"], outgoing) &&
            (!Same(pending[@"idfv"], outgoing) || Same(pending[@"resetRecovery"], @YES)) &&
            UUIDValue(pending[@"transaction"]) &&
            [@[@"exchanging", @"parking", @"publishing", @"replaying", @"identity-pending", @"identity-committed",
               @"reset-parking", @"reset-publishing"] containsObject:pending[@"phase"]] &&
            [pending[@"date"] isKindOfClass:NSDate.class] && [pending[@"steps"] isKindOfClass:NSArray.class] &&
            [pending[@"cursor"] isKindOfClass:NSNumber.class] && [pending[@"saveCurrent"] isKindOfClass:NSNumber.class]) return pending;
        Fail(error, @"Directory rotation journal is invalid.");
        return nil;
    }
    if (![pending[@"archiveSHA"] isKindOfClass:NSString.class] || [pending[@"archiveSHA"] length] != 64 ||
        ![pending[@"date"] isKindOfClass:NSDate.class]) {
        Fail(error, @"Restoration state is invalid.");
        return nil;
    }
    if ((![pending[@"stateArchiveSHA"] isKindOfClass:NSString.class] || [pending[@"stateArchiveSHA"] length] != 64)) { Fail(error, @"Restoration state archive identity is invalid."); return nil; }
    if (pending[@"phase"] && ![@[@"resetting", @"restoring", @"identity-pending", @"identity-committed"] containsObject:pending[@"phase"]]) { Fail(error, @"Restoration phase is invalid."); return nil; }
    if(pending[@"resetRecovery"] && (![pending[@"resetRecovery"]isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)pending[@"resetRecovery"])!=CFBooleanGetTypeID())){Fail(error,@"Invalid reset recovery state.");return nil;}
    return pending;
}
- (NSDictionary *)target:(NSString *)bundle error:(NSError **)error {
    NSDictionary *value = [self.backend resolveBundle:bundle error:error];
    if (![value isKindOfClass:NSDictionary.class] || !Same(value[@"bundleID"], bundle) || !PlainString(value[@"token"]) || !PlainString(value[@"version"]) || !PlainString(value[@"build"]) || ![value[@"containers"] isKindOfClass:NSDictionary.class] || !value[@"containers"][@"data"] || ![value[@"keychainGroups"] isKindOfClass:NSArray.class]) { if (error && !*error) Fail(error, @"Cannot verify the selected application."); return nil; }
    NSMutableDictionary *roots = [NSMutableDictionary new], *mapping = [NSMutableDictionary new], *pins = [NSMutableDictionary new];
    for (id identifier in value[@"containers"]) if (!PlainString(identifier)) { Fail(error, @"Invalid application container identifier."); return nil; }
    NSArray *ids = [[value[@"containers"] allKeys] sortedArrayUsingSelector:@selector(compare:)]; NSUInteger group = 0;
    for (id identifier in ids) {
        id path = value[@"containers"][identifier];
        if (!PlainString(identifier) || !PlainString(path) || ![path isAbsolutePath]) { Fail(error, @"Invalid application container."); return nil; }
        struct stat info; char *resolved = realpath([path fileSystemRepresentation], NULL);
        if (!resolved || lstat([path fileSystemRepresentation], &info) || !S_ISDIR(info.st_mode)) { if (resolved) free(resolved); Fail(error, @"Application container is unavailable."); return nil; }
        NSString *physical = @(resolved); free(resolved);
        if (lstat(physical.fileSystemRepresentation, &info) || !S_ISDIR(info.st_mode)) { Fail(error, @"Application container is unsafe."); return nil; }
        if (Overlaps(physical, self.root)) { Fail(error, @"Backup storage and application containers must not overlap."); return nil; }
        NSString *prefix = [identifier isEqual:@"data"] ? @"containers/data" : [NSString stringWithFormat:@"containers/group-%04lu", (unsigned long)group++];
        for (NSString *other in roots.allValues) if (Overlaps(physical, other)) { Fail(error, @"Application containers overlap."); return nil; }
        roots[prefix] = physical; mapping[prefix] = @{ @"containerID": identifier, @"nativePath": physical }; pins[prefix] = @{ @"device": @((uint64_t)info.st_dev), @"inode": @((uint64_t)info.st_ino) };
    }
    for (id groupID in value[@"keychainGroups"]) if (!PlainString(groupID)) { Fail(error, @"Invalid application credential scope."); return nil; }
    id externalPaths = value[@"externalPaths"] ?: @[];
    NSMutableDictionary *external = [NSMutableDictionary new];
    if (![externalPaths isKindOfClass:NSArray.class]) { Fail(error, @"Application external scope is invalid."); return nil; }
    for (id path in externalPaths) {
        if (!PlainString(path) || ![path hasPrefix:@"/"] || [path hasSuffix:@"/"] ||
            [path containsString:@"//"] || [path containsString:@"/./"] || [path containsString:@"/../"] ||
            [path hasSuffix:@"/."] || [path hasSuffix:@"/.."] || Overlaps(path, self.root)) {
            Fail(error, @"An application external storage path is invalid."); return nil;
        }
        for (NSString *other in roots.allValues) if (Overlaps(path, other)) {
            Fail(error, @"Application storage scopes overlap."); return nil;
        }
    }
    NSUInteger leaf = 0;
    for (NSString *path in [[[NSSet setWithArray:externalPaths] allObjects] sortedArrayUsingSelector:@selector(compare:)]) {
        for (NSString *other in external.allValues) if (Overlaps(path, other)) {
            Fail(error, @"Application external storage scopes overlap."); return nil;
        }
        external[[NSString stringWithFormat:@"containers/external-%04lu", (unsigned long)leaf++]] = path;
    }
    return @{ @"target": value, @"roots": roots, @"mapping": mapping, @"pins": pins, @"externalPaths":external };
}
- (BOOL)guard:(NSDictionary *)context directory:(SHDWStateDirectory *)directory refresh:(BOOL)refresh error:(NSError **)error {
    if (![self checkDirectory:directory error:error] || ![self.backend assertStopped:context[@"target"] error:error]) return NO;
    for (NSString *prefix in context[@"roots"]) {
        struct stat info; NSString *path = context[@"roots"][prefix]; NSDictionary *pin = context[@"pins"][prefix];
        if (lstat(path.fileSystemRepresentation, &info) || !S_ISDIR(info.st_mode) || (uint64_t)info.st_dev != [pin[@"device"] unsignedLongLongValue] || (uint64_t)info.st_ino != [pin[@"inode"] unsignedLongLongValue]) return Fail(error, @"Application containers changed.");
    }
    if (refresh) {
        NSDictionary *again = [self target:context[@"target"][@"bundleID"] error:error]; if (!again) return NO;
        for (NSString *key in @[@"bundleID", @"token", @"version", @"build", @"keychainGroups"]) if (!Same(again[@"target"][key], context[@"target"][key])) return Fail(error, @"Application installation changed.");
        if (!Same(again[@"mapping"], context[@"mapping"]) || !Same(again[@"pins"], context[@"pins"]) || !Same(again[@"externalPaths"], context[@"externalPaths"])) return Fail(error, @"Application containers changed.");
    }
    return YES;
}
- (void)event:(NSString *)phase stage:(NSString *)stage { if (self.progressHandler) self.progressHandler(@{ @"phase": phase, @"stage": stage }); }
- (BOOL)stopForTransfer:(NSDictionary *)context directory:(SHDWStateDirectory *)directory error:(NSError **)error {
    NSDictionary *target = context[@"target"];
    if ([self.backend respondsToSelector:@selector(stopTarget:settleFor:error:)]) {
        if (![self.backend stopTarget:target settleFor:BackupStopSettleDuration error:error]) return NO;
    } else if (![self.backend stopTarget:target error:error] ||
               ![self.backend waitForStoppedTarget:target duration:BackupStopSettleDuration error:error]) {
        return NO;
    }
    return [self guard:context directory:directory refresh:YES error:error];
}
- (SHDWStateProgress)archiveProgressForPhase:(NSString *)phase {
    return ^(NSDictionary *event) {
        if (self.progressHandler) { NSMutableDictionary *value = [event mutableCopy]; value[@"phase"] = phase; self.progressHandler(value); }
    };
}
- (NSDictionary *)fingerprint:(NSDictionary *)context error:(NSError **)error {
    NSDictionary *value = [self.backend captureFingerprintForTarget:context[@"target"] error:error];
    if (![value isKindOfClass:NSDictionary.class] || ![value[@"data"] isKindOfClass:NSDictionary.class] || ![value[@"configuration"] isKindOfClass:NSDictionary.class] || ![value[@"locked"] isKindOfClass:NSNumber.class] || !UUIDValue(value[@"data"][@"VendorIdentifier"]) || !Same(value[@"data"][@"VendorIdentifier"], UUIDValue(value[@"data"][@"VendorIdentifier"]))) { if (error && !*error) Fail(error, @"The application has no valid fingerprint."); return nil; }
    if (value[@"resetBaseline"] && !SHDWFingerprintResetBaselineValid(value[@"resetBaseline"])) { FailCode(error, @"invalid_archive", @"Directory reset baseline is invalid."); return nil; }
    return [self.backend validateFingerprint:value target:context[@"target"] error:error] ? value : nil;
}
- (BOOL)validateArchiveOwnership:(NSDictionary *)info error:(NSError **)error {
    if (![info[@"entries"] isKindOfClass:NSArray.class]) return Fail(error, @"Archive entries are invalid.");
    for (id entry in info[@"entries"]) {
        if (![entry isKindOfClass:NSDictionary.class] || ![entry[@"path"] isKindOfClass:NSString.class]) return Fail(error, @"Archive entry is invalid.");
        if (![entry[@"path"] hasPrefix:@"containers/"]) continue;
        if (![entry[@"uid"] isKindOfClass:NSNumber.class] || ![entry[@"gid"] isKindOfClass:NSNumber.class] || ![entry[@"mode"] isKindOfClass:NSNumber.class] ||
            [entry[@"mode"] unsignedLongLongValue] > 07777 || ([entry[@"mode"] unsignedLongLongValue] & (S_ISUID | S_ISGID))) return Fail(error, @"Application archive ownership or permissions are not supported.");
    }
    return YES;
}
- (NSString *)ownerOfManifest:(NSDictionary *)manifest error:(NSError **)error {
    id owner = manifest[@"owner"] ?: @"phone";
    if (![@[@"phone", @"rv"] containsObject:owner] || manifest[@"owner_id"]) {
        FailCode(error, @"invalid_archive", @"Invalid backup ownership metadata."); return nil;
    }
    return owner;
}
- (BOOL)accessManifest:(NSDictionary *)manifest error:(NSError **)error {
    NSString *owner = [self ownerOfManifest:manifest error:error]; if (!owner) return NO;
    NSString *requester = self.requester ?: @"phone";
    if (![@[@"phone", @"rv"] containsObject:requester]) return FailCode(error,@"invalid_request",@"Invalid backup requester.");
    return Same(owner, requester) || FailCode(error,@"ownership_conflict",@"This backup is controlled by the other owner.");
}
- (NSDictionary *)manifest:(NSString *)bundle idfv:(NSString *)idfv directory:(SHDWStateDirectory *)directory verify:(BOOL)verify error:(NSError **)error {
    int fd = openat(directory.snapshots, idfv.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC); if (fd < 0) { POSIXFail(error,@"Snapshot is unavailable."); return nil; }
    NSDictionary *manifest = nil;
    @try {
        struct stat info;
        if (fstat(fd, &info) || !PrivateNode(info, YES, self.ownerUID, self.ownerGID)) { Fail(error, @"Snapshot directory is unsafe."); return nil; }
        SHDWDataLayout layout = SHDWReadDataLayout(fd, &info);
        BOOL tree = layout == SHDWDataDirectory;
        if (layout == SHDWDataInvalid || !PrivateNode(info, tree, self.ownerUID, self.ownerGID)) {
            FailCode(error, @"invalid_archive", @"Snapshot data payload is unavailable or ambiguous.");
            return nil;
        }
        id value = ReadPlistAt(fd, @"manifest.plist", self.ownerUID, self.ownerGID, error);
        if (![value isKindOfClass:NSDictionary.class] || !Same(value[@"format"], StateFormat) || !Same(value[@"bundleID"], bundle) || !Same(value[@"idfv"], idfv) || !Metadata(@{ @"title": value[@"title"] ?: @0, @"note": value[@"note"] ?: @0 }, bundle, NULL) || ![value[@"date"] isKindOfClass:NSDate.class] || !PlainString(value[@"version"]) || !PlainString(value[@"build"]) || ![value[@"roots"] isKindOfClass:NSDictionary.class] || ![value[@"roots"] count] || ![value[@"archiveInfo"] isKindOfClass:NSDictionary.class] || ![value[@"keychainGroups"] isKindOfClass:NSArray.class]) { if (error && !*error) FailCode(error,@"invalid_archive",@"Snapshot manifest is invalid."); return nil; }
        if (value[@"deleteLocked"] && CFGetTypeID((__bridge CFTypeRef)value[@"deleteLocked"]) != CFBooleanGetTypeID()) { FailCode(error,@"invalid_archive",@"Invalid backup deletion lock."); return nil; }
        if (![self ownerOfManifest:value error:error] || ![self validateArchiveOwnership:value[@"archiveInfo"] error:error]) return nil;
        NSMutableDictionary *sourceRoots = [NSMutableDictionary new];
        for (id prefix in value[@"roots"]) { id root = value[@"roots"][prefix]; if (![prefix isKindOfClass:NSString.class] || ![prefix hasPrefix:@"containers/"] || ![root isKindOfClass:NSDictionary.class] || !PlainString(root[@"containerID"]) || !PlainString(root[@"nativePath"]) || ![root[@"nativePath"] isAbsolutePath]) { FailCode(error,@"invalid_archive",@"Snapshot container mapping is invalid."); return nil; } sourceRoots[prefix] = root[@"nativePath"]; }
        NSDictionary *external = value[@"externalPaths"] ?: @{};
        if (![external isKindOfClass:NSDictionary.class] || (!tree && external.count)) {
            FailCode(error, @"invalid_archive", @"Snapshot external storage mapping is invalid."); return nil;
        }
        for (id prefix in external) {
            NSString *path = external[prefix];
            if (!PlainString(prefix) || ![prefix hasPrefix:@"containers/external-"] ||
                !Same([prefix stringByDeletingLastPathComponent], @"containers") || sourceRoots[prefix] ||
                !PlainString(path) || !path.isAbsolutePath) {
                FailCode(error, @"invalid_archive", @"Snapshot external storage mapping is invalid."); return nil;
            }
            sourceRoots[prefix] = path;
        }
        if (!Same(value[@"archiveInfo"][@"format"], tree ? @"directory" : @"pax") || !Same(sourceRoots, value[@"archiveInfo"][@"sourceRoots"])) { FailCode(error,@"invalid_archive",@"Snapshot archive mapping differs."); return nil; }
        {
            NSDictionary *stateInfo = value[@"stateArchiveInfo"];
            if (![stateInfo isKindOfClass:NSDictionary.class] || !Same(stateInfo[@"sourceRoots"], @{}) || ![stateInfo[@"entries"] isKindOfClass:NSArray.class] || [stateInfo[@"entries"] count] != 3) { FailCode(error,@"invalid_archive",@"Snapshot state archive is invalid."); return nil; }
            NSMutableSet *names = [NSMutableSet new];
            for (id entry in stateInfo[@"entries"]) {
                if (![entry isKindOfClass:NSDictionary.class] || ![entry[@"path"] isKindOfClass:NSString.class] || !Same(entry[@"type"], @"file")) { FailCode(error,@"invalid_archive",@"Snapshot state archive entry is invalid."); return nil; }
                [names addObject:entry[@"path"]];
            }
            if (![names isEqual:[NSSet setWithArray:@[IdentityPayload, KeychainPayload, PreferencesPayload]]]) { FailCode(error,@"invalid_archive",@"Snapshot state payload scope differs."); return nil; }
            for (NSDictionary *entry in value[@"archiveInfo"][@"entries"]) {
                BOOL contained = NO;
                for (NSString *prefix in sourceRoots) if ([entry[@"path"] isEqual:prefix] || [entry[@"path"] hasPrefix:[prefix stringByAppendingString:@"/"]]) { contained = YES; break; }
                if (!contained) { Fail(error, @"Application archive contains an unexpected payload."); return nil; }
            }
        }
        if (verify && tree) {
            NSString *path = [[directory.path stringByAppendingPathComponent:@"snapshots"] stringByAppendingPathComponent:[idfv stringByAppendingPathComponent:@"data"]];
            if (![SHDWStateArchive verifyDirectoryPath:path info:value[@"archiveInfo"] progress:self.progressHandler error:error]) return nil;
        }
        for (NSString *name in tree ? @[@"state.tar.zst"] : @[@"data.tar.zst", @"state.tar.zst"]) {
            if (fstatat(fd, name.fileSystemRepresentation, &info, AT_SYMLINK_NOFOLLOW) || !PrivateNode(info, NO, self.ownerUID, self.ownerGID)) { FailCode(error,@"invalid_archive",@"Snapshot archive is unsafe."); return nil; }
            NSString *archive = [[directory.path stringByAppendingPathComponent:@"snapshots"] stringByAppendingPathComponent:[idfv stringByAppendingPathComponent:name]];
            NSDictionary *archiveInfo = value[[name isEqual:@"data.tar.zst"] ? @"archiveInfo" : @"stateArchiveInfo"];
            if (verify && ![SHDWStateArchive verifyPath:archive info:archiveInfo progress:self.progressHandler error:error]) return nil;
        }
        manifest = value;
    } @finally { close(fd); }
    return manifest;
}
- (NSDictionary *)previousActiveManifest:(NSString *)bundle idfv:(NSString *)idfv
                                 directory:(SHDWStateDirectory *)directory error:(NSError **)error {
    int fd = openat(directory.snapshots, idfv.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) { POSIXFail(error, @"Cannot open the active environment slot."); return nil; }
    @try {
        struct stat info;
        if (fstat(fd, &info) || !PrivateNode(info, YES, self.ownerUID, self.ownerGID)) {
            Fail(error, @"The active environment slot is unsafe."); return nil;
        }
        if (!RotationMetadataOnly(fd)) return [self manifest:bundle idfv:idfv directory:directory verify:NO error:error];
        id value = ReadPlistAt(fd, @"manifest.plist", self.ownerUID, self.ownerGID, error);
        if (![value isKindOfClass:NSDictionary.class] || !Same(value[@"format"], StateFormat) ||
            ![value[@"archiveInfo"] isKindOfClass:NSDictionary.class] ||
            !Same(value[@"archiveInfo"][@"format"], @"directory") || !Same(value[@"bundleID"], bundle) ||
            !Same(value[@"idfv"], idfv) || !Metadata(@{@"title":value[@"title"] ?: @0, @"note":value[@"note"] ?: @0}, bundle, NULL)) {
            if (error && !*error) Fail(error, @"The active environment metadata is invalid.");
            return nil;
        }
        return value;
    } @finally { close(fd); }
}
- (NSDictionary *)payloads:(NSDictionary *)manifest directory:(SHDWStateDirectory *)directory error:(NSError **)error {
    NSString *path = [[directory.path stringByAppendingPathComponent:@"snapshots"] stringByAppendingPathComponent:[manifest[@"idfv"] stringByAppendingPathComponent:@"state.tar.zst"]];
    return [self payloads:manifest atPath:path error:error];
}
- (NSDictionary *)payloads:(NSDictionary *)manifest atPath:(NSString *)path error:(NSError **)error {
    NSDictionary *data = [SHDWStateArchive readPayloadsAtPath:path info:manifest[@"stateArchiveInfo"] names:@[IdentityPayload, KeychainPayload, PreferencesPayload] error:error]; if (!data) return nil;
    id identity = [NSPropertyListSerialization propertyListWithData:data[IdentityPayload] ?: [NSData data] options:NSPropertyListImmutable format:NULL error:error];
    id keychain = [NSPropertyListSerialization propertyListWithData:data[KeychainPayload] ?: [NSData data] options:NSPropertyListImmutable format:NULL error:error];
    if (![identity isKindOfClass:NSDictionary.class] || [identity count] != (identity[@"resetBaseline"] ? 3 : 2) || (identity[@"resetBaseline"] && !SHDWFingerprintResetBaselineValid(identity[@"resetBaseline"])) || ![identity[@"data"] isKindOfClass:NSDictionary.class] || ![identity[@"configuration"] isKindOfClass:NSDictionary.class] || !Same(identity[@"data"][@"VendorIdentifier"], manifest[@"idfv"]) || ![keychain isKindOfClass:NSArray.class]) { if (error && !*error) FailCode(error,@"invalid_archive",@"Snapshot identity or credential payload is invalid."); return nil; }
    NSMutableDictionary *result = [@{ @"fingerprint": @{ @"data": identity[@"data"], @"configuration": identity[@"configuration"], @"locked": @YES }, @"keychain": keychain } mutableCopy];
    if (identity[@"resetBaseline"]) { NSMutableDictionary *fingerprint = [result[@"fingerprint"] mutableCopy]; fingerprint[@"resetBaseline"] = identity[@"resetBaseline"]; result[@"fingerprint"] = fingerprint; }
    {
        id preferences = [NSPropertyListSerialization propertyListWithData:data[PreferencesPayload] ?: [NSData data] options:NSPropertyListImmutable format:NULL error:error];
        if (![preferences isKindOfClass:NSDictionary.class]) { if (error && !*error) FailCode(error,@"invalid_archive",@"Snapshot preferences are invalid."); return nil; }
        result[@"preferences"] = preferences;
    }
    return result;
}
- (BOOL)records:(NSArray *)a equal:(NSArray *)b {
    if (![a isKindOfClass:NSArray.class] || ![b isKindOfClass:NSArray.class] || a.count != b.count) return NO;
    NSCountedSet *left = [[NSCountedSet alloc] initWithArray:a], *right = [[NSCountedSet alloc] initWithArray:b];
    for (id value in left) if ([left countForObject:value] != [right countForObject:value]) return NO;
    return YES;
}
- (BOOL)checkActiveSnapshot:(NSString *)identity directory:(SHDWStateDirectory *)directory
                   previous:(NSDictionary **)previous error:(NSError **)error {
    if (previous) *previous = nil;
    struct stat info;
    if (fstatat(directory.snapshots, identity.fileSystemRepresentation, &info, AT_SYMLINK_NOFOLLOW))
        return errno == ENOENT || POSIXFail(error, @"Cannot inspect the active snapshot.");
    NSDictionary *manifest = [self previousActiveManifest:directory.path.lastPathComponent
                                                    idfv:identity directory:directory error:error];
    if (!manifest || ![self accessManifest:manifest error:error]) return NO;
    if (previous) *previous = manifest;
    return YES;
}
- (NSDictionary *)backupStoppedContext:(NSDictionary *)context metadata:(NSDictionary *)metadata
                      directory:(SHDWStateDirectory *)directory active:(NSString *)active error:(NSError **)error {
    NSString *bundle = context[@"target"][@"bundleID"];
    BOOL tree = self.usesDirectoryBackups;
    BOOL cacheTouched=NO, cacheCommitted=NO;
    @try {
    if(![self prepareIndexMutation:directory error:error])return nil;
    cacheTouched=YES;
    [self recordIndexStatus:SHDWBackupStatusBackingUp bundle:bundle idfv:active];
    if (![self.backend flushPreferencesForTarget:context[@"target"] error:error]) return nil;
    if (![self guard:context directory:directory refresh:YES error:error]) return nil;
    NSDictionary *fingerprint = [self fingerprint:context error:error]; if (!fingerprint) return nil;
    NSString *idfv = fingerprint[@"data"][@"VendorIdentifier"];
    if (active && !Same(active, idfv)) {
        FailCode(error, @"idfv_mismatch", @"The application identity changed before backup.");
        return nil;
    }
    NSArray *records = [self.backend captureKeychainForTarget:context[@"target"] error:error];
    if (![records isKindOfClass:NSArray.class] || ![self.backend validateKeychain:records target:context[@"target"] error:error]) { if (error && !*error) Fail(error, @"Cannot capture application credentials."); return nil; }
    NSDictionary *preferences = [self.backend capturePreferencesForTarget:context[@"target"] error:error];
    if (![preferences isKindOfClass:NSDictionary.class] || ![self.backend validatePreferences:preferences target:context[@"target"] error:error]) return nil;
    struct stat previousInfo; BOOL replacing = fstatat(directory.snapshots, idfv.fileSystemRepresentation, &previousInfo, AT_SYMLINK_NOFOLLOW) == 0;
    if (!replacing && errno != ENOENT) { POSIXFail(error, @"Cannot inspect the existing snapshot."); return nil; }
    NSDictionary *previous = replacing ? [self previousActiveManifest:bundle idfv:idfv directory:directory error:error] : nil; if (replacing && !previous) return nil;
    if (previous && ![self accessManifest:previous error:error]) return nil;
    NSDate *backupDate = NSDate.date;
    NSDateFormatter *nameFormatter = [NSDateFormatter new]; nameFormatter.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"]; nameFormatter.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    NSDictionary *display = @{
        @"title":metadata[@"title"] ?: previous[@"title"] ?: [nameFormatter stringFromDate:backupDate],
        @"note":metadata[@"note"] ?: previous[@"note"] ?: @""
    };
    NSMutableDictionary *identity = [@{ @"data": fingerprint[@"data"], @"configuration": fingerprint[@"configuration"] } mutableCopy];
    if (fingerprint[@"resetBaseline"]) identity[@"resetBaseline"] = fingerprint[@"resetBaseline"];
    NSData *identityData = Encode(identity, error), *keychainData = Encode(records, error), *preferencesData = Encode(preferences, error); if (!identityData || !keychainData || !preferencesData || identityData.length > MaximumPayloadSize || keychainData.length > MaximumPayloadSize || preferencesData.length > MaximumPayloadSize) { if (error && !*error) Fail(error, @"Snapshot identity or credentials are too large."); return nil; }
    NSString *stage = [@".capture-" stringByAppendingString:NSUUID.UUID.UUIDString];
    if (![self guard:context directory:directory refresh:YES error:error]) return nil;
    // Reclaim only after request/source preflight; invalid requests remain read-only.
    CollectAbandonedSnapshots(directory.fd);
    if (!MakeDirectory(directory.fd, stage.fileSystemRepresentation, self.ownerUID, self.ownerGID, NO, error)) { if (error && !*error) POSIXFail(error, @"Cannot create snapshot staging."); return nil; }
    int stageFD = openat(directory.fd, stage.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (stageFD < 0) { POSIXFail(error, @"Cannot open snapshot staging."); unlinkat(directory.fd, stage.fileSystemRepresentation, AT_REMOVEDIR); return nil; }
    BOOL keepStage = NO, published = NO; NSDictionary *result = nil;
    @try {
        NSString *archive = [[directory.path stringByAppendingPathComponent:stage] stringByAppendingPathComponent:tree ? @"data" : @"data.tar.zst"];
        SHDWStateProgress progress = [self archiveProgressForPhase:@"backup"];
        NSDictionary *archiveInfo = tree ? [SHDWStateArchive captureDirectoryRoots:context[@"roots"] externalPaths:context[@"externalPaths"] toPath:archive progress:progress error:error]
            : [SHDWStateArchive captureRoots:context[@"roots"] payloads:@{} toPath:archive progress:progress error:error];
        if (!archiveInfo || ![self validateArchiveOwnership:archiveInfo error:error]) return nil;
        if (tree) {
            int dataFD = openat(stageFD, "data", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            BOOL success = dataFD >= 0 && SetOwner(dataFD, self.ownerUID, self.ownerGID, error) && !fsync(dataFD);
            if (dataFD >= 0) close(dataFD);
            if (!success || ![SHDWStateArchive verifyDirectoryPath:archive info:archiveInfo progress:progress error:error]) {
                if (error && !*error) POSIXFail(error, @"Cannot synchronize directory backup.");
                return nil;
            }
        }
        NSString *stateArchive = [[directory.path stringByAppendingPathComponent:stage] stringByAppendingPathComponent:@"state.tar.zst"];
        NSDictionary *stateArchiveInfo = [SHDWStateArchive captureRoots:@{} payloads:@{ IdentityPayload: identityData, KeychainPayload: keychainData, PreferencesPayload: preferencesData } toPath:stateArchive progress:progress error:error];
        if (!stateArchiveInfo) return nil;
        NSDictionary *live = [self fingerprint:context error:error]; NSArray *again = [self.backend captureKeychainForTarget:context[@"target"] error:error];
        if (!live || !again || !Same(preferences, [self.backend capturePreferencesForTarget:context[@"target"] error:error]) || !Same(live[@"data"], identity[@"data"]) || !Same(live[@"configuration"], identity[@"configuration"]) || !Same(live[@"resetBaseline"], identity[@"resetBaseline"]) || ![self records:records equal:again]) { if (error && !*error) Fail(error, @"Application state changed during backup."); return nil; }
        NSMutableDictionary *manifest = [@{ @"format": StateFormat, @"bundleID": bundle, @"idfv": idfv, @"title": display[@"title"], @"note": display[@"note"], @"date": backupDate, @"version": context[@"target"][@"version"], @"build": context[@"target"][@"build"], @"roots": context[@"mapping"], @"keychainGroups": context[@"target"][@"keychainGroups"], @"archiveInfo": archiveInfo, @"stateArchiveInfo": stateArchiveInfo } mutableCopy];
        if (tree && [context[@"externalPaths"] count]) manifest[@"externalPaths"] = context[@"externalPaths"];
        manifest[@"owner"] = @"phone";
        if (previous[@"deleteLocked"]) manifest[@"deleteLocked"] = previous[@"deleteLocked"];
        NSString *digest = fingerprint[@"digest"];
        NSCharacterSet *hex = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"];
        if ([digest isKindOfClass:NSString.class] && digest.length == 64 && [digest rangeOfCharacterFromSet:hex.invertedSet].location == NSNotFound) manifest[@"digest"] = digest;
        SetBackupAppleMetadata(manifest, previous, records, self.backend);
        if (!WritePlistAt(stageFD, @"manifest.plist", manifest, error)) return nil;
        for (NSString *name in tree ? @[@"state.tar.zst"] : @[@"data.tar.zst", @"state.tar.zst"]) {
            int archiveFD = openat(stageFD, name.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC); struct stat archiveStat;
            if (archiveFD < 0 || fstat(archiveFD, &archiveStat) || (!PrivateNode(archiveStat, NO, geteuid(), getegid()) && !PrivateNode(archiveStat, NO, geteuid(), self.ownerGID)) || !SetOwner(archiveFD, self.ownerUID, self.ownerGID, error) || fsync(archiveFD)) { if (archiveFD >= 0) close(archiveFD); Fail(error, @"Cannot synchronize the captured archive."); return nil; } close(archiveFD);
        }
        [self event:@"backup" stage:@"publish"];
        if (![self guard:context directory:directory refresh:YES error:error]) return nil;
        if (fsync(stageFD)) { POSIXFail(error, @"Cannot synchronize snapshot staging."); return nil; }
        struct stat current;
        if (replacing) {
            if (fstatat(directory.snapshots, idfv.fileSystemRepresentation, &current, AT_SYMLINK_NOFOLLOW) || !SameNode(current, previousInfo) || !Same(previous, [self previousActiveManifest:bundle idfv:idfv directory:directory error:error])) { if (error && !*error) Fail(error, @"The previous snapshot changed."); return nil; }
#if defined(__APPLE__) && defined(RENAME_SWAP)
            if (renameatx_np(directory.fd, stage.fileSystemRepresentation, directory.snapshots, idfv.fileSystemRepresentation, RENAME_SWAP)) { POSIXFail(error, @"Atomic snapshot replacement is unavailable."); return nil; }
#else
            Fail(error, @"Atomic snapshot replacement is unavailable."); return nil;
#endif
        } else {
#if defined(__APPLE__) && defined(RENAME_EXCL)
            if (renameatx_np(directory.fd, stage.fileSystemRepresentation, directory.snapshots, idfv.fileSystemRepresentation, RENAME_EXCL)) { POSIXFail(error, @"Cannot publish the new snapshot."); return nil; }
#else
            if (renameat(directory.fd, stage.fileSystemRepresentation, directory.snapshots, idfv.fileSystemRepresentation)) { POSIXFail(error, @"Cannot publish the new snapshot."); return nil; }
#endif
        }
        published = YES; keepStage = replacing;
        if (fsync(directory.snapshots) || fsync(directory.fd)) {
            POSIXFail(error, @"Cannot synchronize the published snapshot.");
#if defined(__APPLE__) && defined(RENAME_SWAP)
            if (replacing && !renameatx_np(directory.fd, stage.fileSystemRepresentation, directory.snapshots, idfv.fileSystemRepresentation, RENAME_SWAP)) { published = NO; keepStage = NO; fsync(directory.snapshots); fsync(directory.fd); }
#endif
            return nil;
        }
        // Publication is committed. Deferred private cleanup must not turn a
        // successful replacement into a reported failed backup.
        if (replacing && !fstatat(directory.fd, stage.fileSystemRepresentation, &current, AT_SYMLINK_NOFOLLOW) && SameNode(current, previousInfo)) {
            NSError *cleanupError = nil;
            if (RemoveChild(directory.fd, stage.fileSystemRepresentation, nil, &cleanupError)) { keepStage = NO; fsync(directory.fd); }
        }
        result = manifest;
        [self recordIndexManifest:manifest fingerprint:fingerprint status:SHDWBackupStatusBackedUp];
        directory.indexCanCommit=YES;
    } @finally {
        close(stageFD);
        if (!keepStage && !published) { NSError *cleanupError = nil; if (!RemoveChild(directory.fd, stage.fileSystemRepresentation, nil, &cleanupError) && error && !*error) *error = cleanupError; }
    }
    if (result) CollectAbandonedSnapshots(directory.fd);
    cacheCommitted=result != nil;
    return result;
    } @finally {
        if(cacheTouched && !cacheCommitted) [self recordIndexStatus:SHDWBackupStatusBackupFailed bundle:bundle idfv:active];
    }
}
- (NSDictionary *)backupBundle:(NSString *)bundleID metadata:(NSDictionary *)metadata error:(NSError **)error {
    SHDWStateDirectory *operationDirectory = nil;
    @try {
        if (error) *error = nil;
        if (!BundleValue(bundleID)) { FailCode(error,@"invalid_request",@"Invalid application identifier."); return nil; }
        NSDictionary *edits = BackupEdits(metadata, error);
        if (!edits) return nil;
        // Resolve overlap before creating even lock or catalog files: storage
        // accidentally inside a live container must remain untouched.
        NSDictionary *context = [self target:bundleID error:error];
        if (!context) return nil;
        SHDWStateDirectory *directory = operationDirectory = [self directory:bundleID create:YES exclusive:YES missing:NULL error:error];
        if (!directory) return nil;
        NSDictionary *pending = [self pending:directory error:error];
        if (!pending) return nil;
        if (pending.count) {
            FailCode(error, @"restore_pending", @"Retry the incomplete restoration before creating a backup.");
            return nil;
        }
        if (self.requester && !Same(self.requester, @"phone")) {
            FailCode(error, @"ownership_conflict", @"Only the phone can capture its active environment.");
            return nil;
        }
        NSString *active = UUIDValue([self.backend currentVendorIdentifierForTarget:context[@"target"] error:error]);
        if (error && *error) return nil;
        if (active && ![self checkActiveSnapshot:active directory:directory previous:NULL error:error]) return nil;
        [self event:@"backup" stage:@"stop"];
        if (![self stopForTransfer:context directory:directory error:error]) return nil;
        return [self backupStoppedContext:context metadata:edits directory:directory active:active error:error];
    } @catch (NSException *exception) { Fail(error, exception.reason ?: @"Backup failed."); return nil; }
    @finally { [self finishIndexDirectory:operationDirectory failure:(error ? *error : nil)]; }
}
- (NSDictionary *)backupAndResetBundle:(NSString *)bundleID expectedIDFV:(NSString *)idfv
    reset:(NSDictionary *(^)(NSDictionary *, NSError **))reset error:(NSError **)error {
    return [self resetBundle:bundleID expectedIDFV:idfv createBackup:YES reset:reset error:error];
}
- (NSDictionary *)discardAndResetBundle:(NSString *)bundleID expectedIDFV:(NSString *)idfv
    reset:(NSDictionary *(^)(NSDictionary *, NSError **))reset error:(NSError **)error {
    return [self resetBundle:bundleID expectedIDFV:idfv createBackup:NO reset:reset error:error];
}
- (BOOL)checkActiveIdentity:(NSString *)expected target:(NSDictionary *)target error:(NSError **)error {
    NSString *current = [self.backend currentVendorIdentifierForTarget:target error:error];
    if (error && *error) return NO;
    return Same(UUIDValue(current), expected) ||
        FailCode(error, @"idfv_mismatch", @"The current application IDFV does not match the requested environment.");
}
- (NSDictionary *)resetBundle:(NSString *)bundleID expectedIDFV:(NSString *)idfv createBackup:(BOOL)createBackup
    reset:(NSDictionary *(^)(NSDictionary *, NSError **))reset error:(NSError **)error {
    SHDWStateDirectory *directory = nil; NSDictionary *saved = nil; BOOL resetting = NO;
    NSString *stage = @"identity";
    @try {
        if (error) *error = nil;
        NSString *expected = UUIDValue(idfv);
        if (!BundleValue(bundleID) || !expected || !reset) { FailCode(error,@"invalid_request",@"A bundle identifier and expected IDFV are required."); return nil; }
        NSDictionary *context = [self target:bundleID error:error]; if (!context) return nil;
        directory = [self directory:bundleID create:YES exclusive:YES missing:NULL error:error]; if (!directory) return nil;
        NSDictionary *pending = [self pending:directory error:error]; if (!pending) return nil;
        if (pending.count) {
            FailCode(error,@"restore_pending",@"Finish the pending restoration before resetting the application.");
            if(error&&*error){NSMutableDictionary *info=[(*error).userInfo mutableCopy];info[@"backupIDFV"]=pending[@"idfv"];*error=[NSError errorWithDomain:(*error).domain code:(*error).code userInfo:info];}
            return nil;
        }
        if (self.requester && !Same(self.requester,@"phone")) {
            FailCode(error,@"ownership_conflict",@"Only the phone can reset its active environment.");
            return nil;
        }
        if (![self checkActiveIdentity:expected target:context[@"target"] error:error]) return nil;
        NSDictionary *previous = nil;
        if (![self checkActiveSnapshot:expected directory:directory previous:&previous error:error]) return nil;
        if (!createBackup && previous) {
            FailCode(error, @"backup_required", @"The current IDFV already has a backup. Use backupAndReset to save the current environment before resetting.");
            return nil;
        }
        if (createBackup) {
            [self event:@"backup" stage:@"stop"];
            if (![self stopForTransfer:context directory:directory error:error]) return nil;
            stage = @"backup";
            if (self.usesDirectoryBackups) {
                [self event:@"backup" stage:@"capture-state"];
                if (![self.backend flushPreferencesForTarget:context[@"target"] error:error]) return nil;
                saved = [self parkForReset:expected context:context directory:directory previous:previous error:error];
            } else {
                saved = [self backupStoppedContext:context metadata:nil directory:directory active:expected error:error];
            }
            if (!saved) return nil;
            if (!Same(saved[@"idfv"],expected)) { FailCode(error,@"idfv_mismatch",@"The application identity changed while its backup was created."); return nil; }
            if ((!self.usesDirectoryBackups && ![self manifest:bundleID idfv:expected directory:directory verify:YES error:error]) ||
                ![self.backend waitForStoppedTarget:context[@"target"] duration:1.0 error:error] ||
                ![self guard:context directory:directory refresh:YES error:error]) return nil;
        } else if (![self.backend stopTarget:context[@"target"] error:error] ||
                   ![self guard:context directory:directory refresh:YES error:error]) return nil;
        if (![self checkActiveIdentity:expected target:context[@"target"] error:error]) return nil;
        if(![self prepareIndexMutation:directory error:error])return nil;
        directory.indexCanCommit=NO;
        stage = @"reset";
        if(createBackup) [self recordIndexStatus:SHDWBackupStatusResetting bundle:bundleID idfv:expected];
        [self event:@"reset" stage:@"prepare"];
        if (createBackup && !self.usesDirectoryBackups) {
            NSString *digest = DataPayloadHash(saved[@"archiveInfo"], error);
            if (!digest) return nil;
            NSDictionary *recovery=@{@"format":saved[@"format"],@"bundleID":bundleID,@"idfv":expected,
                @"archiveSHA":digest,@"stateArchiveSHA":saved[@"stateArchiveInfo"][@"sha256"],@"date":NSDate.date,@"phase":@"resetting",@"resetRecovery":@YES};
            if (!WritePlistAt(directory.fd,@"pending.plist",recovery,error)) return nil;
        }
        resetting = YES;
        NSDictionary *result = reset(context[@"target"],error); if (!result) { if(error&&!*error)Fail(error,@"Reset returned no verified result."); return nil; }
        if (![result[@"verified"] boolValue] || ![self guard:context directory:directory refresh:YES error:error]) { if (error && !*error) Fail(error,@"Reset verification did not pass."); return nil; }
        NSDictionary *fingerprint = [self fingerprint:context error:error]; if (!fingerprint) return nil;
        NSString *updated = fingerprint[@"data"][@"VendorIdentifier"];
        if (Same(updated,expected) || ![fingerprint[@"locked"] boolValue]) { Fail(error,@"The reset did not create a new locked fingerprint."); return nil; }
        if (createBackup && (unlinkat(directory.fd,"pending.plist",0) || fsync(directory.fd))) { POSIXFail(error,@"Cannot finish the verified reset."); return nil; }
        if(createBackup) [self recordIndexStatus:SHDWBackupStatusResetCompleted bundle:bundleID idfv:expected];
        directory.indexCanCommit=YES;
        [self event:@"reset" stage:@"completed"];
        if (!createBackup) return @{@"previous_idfv":expected,@"current_idfv":updated,@"reset":@YES,@"verified":@YES,@"backup_created":@NO};
        return @{@"backup_id":[@"snapshot:" stringByAppendingString:expected],@"idfv":expected,@"previous_idfv":expected,@"current_idfv":updated,@"reset":@YES,@"verified":@YES};
    } @catch (NSException *exception) { if (error && !*error) Fail(error,exception.reason ?: @"Backup and reset failed."); return nil; }
    @finally {
        if (error && *error) {
            NSMutableDictionary *info = [(*error).userInfo mutableCopy]; info[@"step"] = info[@"step"] ?: stage;
            NSDictionary *pending = directory ? [self pending:directory error:NULL] : nil;
            if (saved || ResetParking(pending)) info[@"backupIDFV"] = saved[@"idfv"] ?: pending[@"idfv"];
            if (resetting || (createBackup && self.usesDirectoryBackups && [pending[@"resetRecovery"] boolValue]))
                info[@"stateMayBePartial"] = @YES;
            if(saved) [self recordIndexStatus:([stage isEqual:@"backup"] ? SHDWBackupStatusBackupFailed : SHDWBackupStatusResetFailed) bundle:bundleID idfv:saved[@"idfv"]];
            *error = [NSError errorWithDomain:(*error).domain code:(*error).code userInfo:info];
        }
        [self finishIndexDirectory:directory failure:(error ? *error : nil)];
    }
}
- (NSArray<NSDictionary *> *)catalogBundle:(NSString *)bundleID error:(NSError **)error {
    SHDWStateDirectory *operationDirectory = nil;
    @try {
        if (error) *error = nil; BOOL missing = NO;
        SHDWStateDirectory *directory = operationDirectory = [self directory:bundleID create:NO exclusive:NO missing:&missing error:error]; if (!directory) return missing ? @[] : nil;
        NSDictionary *pending = [self pending:directory error:error]; if (!pending) return nil;
        NSString *current = self.currentIdentityProvider ? UUIDValue(self.currentIdentityProvider(bundleID)) : nil;
        DIR *stream = fdopendir(dup(directory.snapshots)); if (!stream) { POSIXFail(error, @"Cannot enumerate snapshots."); return nil; }
        NSMutableArray *entries = [NSMutableArray new]; BOOL valid = YES;
        @try {
            for (;;) {
                errno = 0; struct dirent *entry = readdir(stream); if (!entry) { if (errno) valid = POSIXFail(error, @"Cannot enumerate snapshots."); break; }
                if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
                NSString *idfv = @(entry->d_name); if (!Same(idfv, UUIDValue(idfv))) continue;
                NSError *itemError = nil;
                BOOL importing = StateImportPending(pending);
                BOOL source = !importing && Same(pending[@"idfv"], idfv);
                if (source && ResetParking(pending)) { [entries addObject:ResetRecoveryEntry(pending)]; continue; }
                BOOL active = !source && Same(current, idfv);
                NSDictionary *manifest = (active || (RotationPending(pending) && source))
                    ? [self previousActiveManifest:bundleID idfv:idfv directory:directory error:&itemError]
                    : [self manifest:bundleID idfv:idfv directory:directory verify:NO error:&itemError];
                if (active && manifest && (![manifest[@"date"] isKindOfClass:NSDate.class] ||
                                           !PlainString(manifest[@"version"]) ||
                                           ![manifest[@"stateArchiveInfo"] isKindOfClass:NSDictionary.class])) {
                    FailCode(&itemError, @"invalid_archive", @"Snapshot manifest is invalid.");
                    manifest = nil;
                }
                NSMutableDictionary *item;
                if (manifest) { item = [manifest mutableCopy]; item[@"owner"] = manifest[@"owner"] ?: @"phone"; }
                else {
                    struct stat info; NSDate *date = [NSDate dateWithTimeIntervalSince1970:0];
                    if (!fstatat(directory.snapshots, entry->d_name, &info, AT_SYMLINK_NOFOLLOW)) date = [NSDate dateWithTimeIntervalSince1970:info.st_mtimespec.tv_sec];
                    item = [@{@"bundleID":bundleID, @"idfv":idfv, @"title":idfv, @"note":@"", @"date":date, @"unavailable":@YES, @"error":itemError.localizedDescription ?: @"Snapshot is unavailable."} mutableCopy];
                }
                if (active && manifest) {
                    NSDictionary *cached = [SHDWAppStateIndex catalogMetadataAtRoot:self.root ownerUID:self.ownerUID
                                                                          ownerGID:self.ownerGID bundle:bundleID idfv:idfv];
                    if (cached) [item addEntriesFromDictionary:cached];
                    [entries addObject:[self decorateIndexEntry:item pending:pending current:current directory:directory]];
                    continue;
                }
                if (importing && Same(pending[@"idfv"], idfv)) item[@"unavailable"] = @YES;
                item[@"restorePending"] = @(pending.count > 0 && !importing); item[@"recoverySource"] = @(source);
                item[@"resetPending"] = @(source && [pending[@"resetRecovery"] boolValue] && !Same(pending[@"phase"],@"identity-committed"));
                item[@"finalizationPending"] = @(source && [@[@"identity-pending", @"identity-committed"] containsObject:pending[@"phase"]] && (![pending[@"resetRecovery"]boolValue] || Same(pending[@"phase"],@"identity-committed")));
                [entries addObject:item];
            }
        } @finally { closedir(stream); }
        if (!valid || ![self checkDirectory:directory error:error]) return nil;
        if (ResetParking(pending) && ![[entries valueForKey:@"idfv"] containsObject:pending[@"idfv"]])
            [entries addObject:ResetRecoveryEntry(pending)];
        [entries sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [b[@"date"] compare:a[@"date"]]; }]; return entries;
    } @finally { [self finishIndexDirectory:operationDirectory failure:(error ? *error : nil)]; }
}
// External transfer uses the same directory authority and pending protection as
// local operations. No live target or device backend is involved.
static NSString *TransferHash(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH]; CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hash = [NSMutableString new]; for (NSUInteger i=0;i<sizeof(digest);i++) [hash appendFormat:@"%02x",digest[i]]; return hash;
}
static NSData *TransferRead(int parent, NSString *name, NSUInteger limit, uid_t uid, gid_t gid, NSError **error) {
    int fd=openat(parent,name.fileSystemRepresentation,O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC); if(fd<0){POSIXFail(error,@"Cannot read transfer file.");return nil;}
    @try { struct stat st;if(fstat(fd,&st)||!PrivateNode(st,NO,uid,gid)||st.st_size<=0||(uint64_t)st.st_size>limit){Fail(error,@"Unsafe or oversized transfer file.");return nil;}
        NSMutableData *data=[NSMutableData dataWithLength:(NSUInteger)st.st_size];NSUInteger offset=0;
        while(offset<data.length){ssize_t n=read(fd,(char *)data.mutableBytes+offset,data.length-offset);if(n<0&&errno==EINTR)continue;if(n<=0){POSIXFail(error,@"Cannot read transfer file.");return nil;}offset+=(NSUInteger)n;}return data;
    } @finally {close(fd);}
}
static BOOL TransferWrite(int parent, NSString *name, NSData *data, uid_t uid, gid_t gid, NSError **error) {
    int fd=openat(parent,name.fileSystemRepresentation,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0600);if(fd<0)return POSIXFail(error,@"Cannot stage transfer file.");
    @try {if(!SetOwner(fd,uid,gid,error))return NO;NSUInteger offset=0;while(offset<data.length){ssize_t n=write(fd,(const char *)data.bytes+offset,data.length-offset);if(n<0&&errno==EINTR)continue;if(n<=0)return POSIXFail(error,@"Cannot stage transfer file.");offset+=(NSUInteger)n;}return fsync(fd)==0?YES:POSIXFail(error,@"Cannot synchronize transfer file.");} @finally{close(fd);}
}
- (NSDictionary *)exportBundle:(NSString *)bundleID idfv:(NSString *)idfv part:(NSString *)part expectedStateSHA:(NSString *)sha error:(NSError **)error {
    SHDWStateDirectory *directory=nil;int fd=-1;
    @try {if(error)*error=nil;NSString *canonical=UUIDValue(idfv);if(!canonical||![@[@"manifest",@"state"] containsObject:part]){FailCode(error,@"invalid_request",@"Invalid transfer selection.");return nil;}
        directory=[self directory:bundleID create:NO exclusive:NO missing:NULL error:error];if(!directory)return nil;
        NSDictionary *pending=[self pending:directory error:error];if(!pending)return nil;
        if(RotationPending(pending)||(StateImportPending(pending)&&Same(pending[@"idfv"],canonical))){
            FailCode(error,@"restore_pending",@"Finish the pending operation before exporting this backup.");return nil;
        }
        NSDictionary *manifest=[self manifest:bundleID idfv:canonical directory:directory verify:NO error:error];if(!manifest)return nil;
        if([part isEqual:@"state"]&&!Same(sha,manifest[@"stateArchiveInfo"][@"sha256"])){Fail(error,@"Snapshot changed; read its manifest again.");return nil;}
        fd=openat(directory.snapshots,canonical.fileSystemRepresentation,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);if(fd<0){POSIXFail(error,@"Cannot open transfer snapshot.");return nil;}
        NSData *metadata=TransferRead(fd,@"manifest.plist",16*1024*1024,self.ownerUID,self.ownerGID,error);if(!metadata)return nil;
        NSData *bytes=[part isEqual:@"manifest"]?metadata:TransferRead(fd,@"state.tar.zst",64*1024*1024,self.ownerUID,self.ownerGID,error);if(!bytes)return nil;
        if([part isEqual:@"state"]&&!Same(TransferHash(bytes),sha)){FailCode(error,@"invalid_archive",@"State checksum mismatch.");return nil;}
        if(![self checkDirectory:directory error:error])return nil;
        NSString *dataSHA=DataPayloadHash(manifest[@"archiveInfo"],error);
        if (!dataSHA) return nil;
        return @{@"data":bytes,@"manifestSHA":TransferHash(metadata),@"stateSHA":manifest[@"stateArchiveInfo"][@"sha256"],@"dataSHA":dataSHA};
    } @finally{if(fd>=0)close(fd);[self finishIndexDirectory:directory failure:(error ? *error : nil)];}
}
#include "StateCookies.inc"

- (BOOL)completeStateImport:(NSDictionary *)journal directory:(SHDWStateDirectory *)directory error:(NSError **)error {
    NSString *idfv = journal[@"idfv"];
    NSString *stageName = [@".capture-" stringByAppendingString:journal[@"transaction"]];
    int staging = RotationOpen(directory.fd, stageName);
    int slot = RotationOpen(directory.snapshots, idfv);
    @try {
        struct stat st;
        if (staging < 0 || slot < 0 || SHDWReadDataLayout(slot, &st) != SHDWDataDirectory ||
            !PrivateNode(st, YES, self.ownerUID, self.ownerGID))
            return Fail(error, @"The directory backup changed during state import.");
        if (![self checkDirectory:directory error:error] || ![self prepareIndexMutation:directory error:error] ||
            !(journal[@"cookiePath"] ? [self applyCookieImport:journal staging:staging slot:slot error:error] :
              ApplyRotationIntent(journal[@"state"], staging, @"state.tar.zst", slot, @"state.tar.zst", error))) return NO;
        [self event:@"import" stage:@"manifest"];
        if (journal[@"manifest"] && !ApplyRotationIntent(journal[@"manifest"], staging, @"manifest.plist", slot, @"manifest.plist", error)) return NO;
        NSDictionary *manifest = [self manifest:journal[@"bundleID"] idfv:idfv directory:directory verify:NO error:error];
        if (!manifest) return NO;
        NSDictionary *payloads = nil;
        if (!journal[@"cookiePath"]) {
            payloads = [self payloads:manifest directory:directory error:error];
            if (!payloads) return NO;
        }
        [self recordIndexManifest:manifest fingerprint:payloads[@"fingerprint"] status:nil];
        if (unlinkat(directory.fd, "pending.plist", 0) || fsync(directory.fd)) {
            POSIXFail(error, @"Cannot finish the state import.");
            if (fstatat(directory.fd, "pending.plist", &st, AT_SYMLINK_NOFOLLOW)) WritePlistAt(directory.fd, @"pending.plist", journal, NULL);
            return NO;
        }
        directory.indexCanCommit = YES;
        CollectAbandonedSnapshots(directory.fd);
        return YES;
    } @finally { if (staging >= 0) close(staging); if (slot >= 0) close(slot); }
}

- (BOOL)importDirectoryState:(NSData *)metadata state:(NSData *)state parsed:(NSDictionary *)parsed
                       source:(int)source directory:(SHDWStateDirectory *)directory error:(NSError **)error {
    if (!Metadata(@{@"title":parsed[@"title"] ?: @0, @"note":parsed[@"note"] ?: @0}, parsed[@"bundleID"], error)) return NO;
    NSString *transaction = NSUUID.UUID.UUIDString;
    NSString *stageName = [@".capture-" stringByAppendingString:transaction];
    if (!MakeDirectory(directory.fd, stageName.fileSystemRepresentation, self.ownerUID, self.ownerGID, NO, error)) return NO;
    int stage = RotationOpen(directory.fd, stageName);
    BOOL retained = NO;
    @try {
        if (stage < 0) return POSIXFail(error, @"Cannot open state import staging.");
        if (!TransferWrite(stage, @"manifest.plist", metadata, self.ownerUID, self.ownerGID, error) ||
            !TransferWrite(stage, @"state.tar.zst", state, self.ownerUID, self.ownerGID, error)) return NO;
        NSString *path = [[directory.path stringByAppendingPathComponent:stageName] stringByAppendingPathComponent:@"state.tar.zst"];
        NSDictionary *payloads = [parsed[@"stateArchiveInfo"] isKindOfClass:NSDictionary.class]
            ? [self payloads:parsed atPath:path error:error] : nil;
        if (!payloads) {
            if (error && !*error) Fail(error, @"Imported state is invalid.");
            return NO;
        }
        if (!ImportedRelayEmailMatches(parsed, payloads, error)) return NO;
        NSArray *stateIntent = RotationIntent(stage, @"state.tar.zst", source, @"state.tar.zst", error);
        NSArray *manifestIntent = stateIntent ? RotationIntent(stage, @"manifest.plist", source, @"manifest.plist", error) : nil;
        if (!manifestIntent || ![self prepareIndexMutation:directory error:error]) return NO;
        if (fsync(stage) || fsync(directory.fd)) return POSIXFail(error, @"Cannot synchronize staged state.");
        NSDictionary *journal = @{@"operation":@"state-import", @"format":StateFormat,
            @"idfv":parsed[@"idfv"], @"bundleID":parsed[@"bundleID"], @"transaction":transaction,
            @"state":stateIntent, @"manifest":manifestIntent};
        if (!WritePlistAt(directory.fd, @"pending.plist", journal, error)) {
            struct stat st;
            retained = !fstatat(directory.fd, "pending.plist", &st, AT_SYMLINK_NOFOLLOW);
            return NO;
        }
        retained = YES;
        return [self completeStateImport:journal directory:directory error:error];
    } @finally {
        if (stage >= 0) close(stage);
        if (!retained) RemoveChild(directory.fd, stageName.fileSystemRepresentation, nil, NULL);
    }
}

- (BOOL)importBundle:(NSString *)bundleID idfv:(NSString *)idfv manifest:(NSData *)metadata state:(NSData *)state expectedManifestSHA:(NSString *)sha error:(NSError **)error {
    SHDWStateDirectory *directory=nil;int source=-1,stageFD=-1,snapshots=-1,candidate=-1;NSString *stage=nil;BOOL published=NO,keepStage=NO;
    @try {if(error)*error=nil;NSString *canonical=UUIDValue(idfv);
        if(!canonical||![metadata isKindOfClass:NSData.class]||!metadata.length||metadata.length>16*1024*1024||![state isKindOfClass:NSData.class]||!state.length||state.length>64*1024*1024||![sha isKindOfClass:NSString.class]||sha.length!=64)return FailCode(error,@"invalid_request",@"Invalid import request.");
        directory=[self directory:bundleID create:NO exclusive:YES missing:NULL error:error];if(!directory)return NO;
        NSDictionary *pending=[self pending:directory error:error];if(!pending)return NO;if(RotationPending(pending)||Same(pending[@"idfv"],canonical))return FailCode(error,@"restore_pending",@"The pending restoration source cannot be replaced.");
        NSDictionary *original=[self manifest:bundleID idfv:canonical directory:directory verify:NO error:error];if(!original || ![self accessManifest:original error:error])return NO;
        source=openat(directory.snapshots,canonical.fileSystemRepresentation,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);if(source<0)return POSIXFail(error,@"Cannot open import snapshot.");
        NSData *old=TransferRead(source,@"manifest.plist",16*1024*1024,self.ownerUID,self.ownerGID,error);if(!old)return NO;
        BOOL tree = Same(original[@"archiveInfo"][@"format"], @"directory");
        if(!Same(TransferHash(old),sha)) {
            if (tree && Same(old, metadata) && Same(TransferHash(state), original[@"stateArchiveInfo"][@"sha256"]) &&
                [self payloads:original directory:directory error:error]) return YES;
            return Fail(error,@"Snapshot changed during transfer.");
        }
        id parsed=[NSPropertyListSerialization propertyListWithData:metadata options:NSPropertyListMutableContainers format:NULL error:error];if(![parsed isKindOfClass:NSDictionary.class])return Fail(error,@"Invalid import manifest.");
        NSMutableDictionary *a=[original mutableCopy],*b=[parsed mutableCopy];for(NSString *key in @[@"stateArchiveInfo",@"title",@"note",@"digest",@"appleRelayEmail"]){[a removeObjectForKey:key];[b removeObjectForKey:key];}if(!Same(a,b))return Fail(error,@"Import cannot change snapshot data or identity.");
        if (tree) {
            if (![self manifest:bundleID idfv:canonical directory:directory verify:YES error:error]) return NO;
            return [self importDirectoryState:metadata state:state parsed:parsed source:source directory:directory error:error];
        }
        stage=[@".capture-" stringByAppendingString:NSUUID.UUID.UUIDString];if(!MakeDirectory(directory.fd,stage.fileSystemRepresentation,self.ownerUID,self.ownerGID,NO,error))return NO;
        stageFD=openat(directory.fd,stage.fileSystemRepresentation,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);if(stageFD<0)return POSIXFail(error,@"Cannot open import staging.");
        if(!MakeDirectory(stageFD,"snapshots",self.ownerUID,self.ownerGID,NO,error))return NO;snapshots=openat(stageFD,"snapshots",O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);if(snapshots<0)return POSIXFail(error,@"Cannot open import staging.");
        if(!MakeDirectory(snapshots,canonical.fileSystemRepresentation,self.ownerUID,self.ownerGID,NO,error))return NO;candidate=openat(snapshots,canonical.fileSystemRepresentation,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);if(candidate<0)return POSIXFail(error,@"Cannot open import staging.");
        if(!TransferWrite(candidate,@"manifest.plist",metadata,self.ownerUID,self.ownerGID,error)||!TransferWrite(candidate,@"state.tar.zst",state,self.ownerUID,self.ownerGID,error))return NO;
        int input=openat(source,"data.tar.zst",O_RDONLY|O_NONBLOCK|O_NOFOLLOW|O_CLOEXEC),output=-1;
        @try {struct stat st;if(input<0||fstat(input,&st)||!PrivateNode(st,NO,self.ownerUID,self.ownerGID))return Fail(error,@"Unsafe source data archive.");output=openat(candidate,"data.tar.zst",O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0600);if(output<0||!SetOwner(output,self.ownerUID,self.ownerGID,error))return NO;
            char buffer[131072];for(;;){ssize_t n=read(input,buffer,sizeof(buffer));if(n<0&&errno==EINTR)continue;if(n<0)return POSIXFail(error,@"Cannot copy snapshot data.");if(!n)break;ssize_t offset=0;while(offset<n){ssize_t w=write(output,buffer+offset,(size_t)(n-offset));if(w<0&&errno==EINTR)continue;if(w<=0)return POSIXFail(error,@"Cannot stage snapshot data.");offset+=w;}}if(fsync(output))return POSIXFail(error,@"Cannot synchronize snapshot data.");
        } @finally{if(input>=0)close(input);if(output>=0)close(output);}
        SHDWStateDirectory *validation=[SHDWStateDirectory new];validation.path=[directory.path stringByAppendingPathComponent:stage];validation.snapshots=dup(snapshots);
        NSDictionary *verified=[self manifest:bundleID idfv:canonical directory:validation verify:YES error:error];
        NSDictionary *verifiedPayloads=verified ? [self payloads:verified directory:validation error:error] : nil;
        if(!verifiedPayloads || !ImportedRelayEmailMatches(verified, verifiedPayloads, error))return NO;
        if(![self checkDirectory:directory error:error]||fsync(candidate)||fsync(snapshots)||fsync(stageFD))return Fail(error,@"Cannot synchronize imported snapshot.");
#if defined(__APPLE__) && defined(RENAME_SWAP)
        if(![self prepareIndexMutation:directory error:error])return NO;
        if(renameatx_np(snapshots,canonical.fileSystemRepresentation,directory.snapshots,canonical.fileSystemRepresentation,RENAME_SWAP))return POSIXFail(error,@"Cannot atomically publish imported snapshot.");
#else
        return Fail(error,@"Atomic snapshot replacement is unavailable.");
#endif
        published=YES;if(fsync(directory.snapshots)||fsync(snapshots)||fsync(directory.fd)) {
#if defined(__APPLE__) && defined(RENAME_SWAP)
            if(!renameatx_np(snapshots,canonical.fileSystemRepresentation,directory.snapshots,canonical.fileSystemRepresentation,RENAME_SWAP)) {
                int syncCatalog=fsync(directory.snapshots),syncStage=fsync(snapshots),syncApp=fsync(directory.fd);
                if(!syncCatalog&&!syncStage&&!syncApp)published=NO;
            }
#endif
            if(published){keepStage=YES;if(error)*error=[NSError errorWithDomain:SHDWAppStateErrorDomain code:3 userInfo:@{NSLocalizedDescriptionKey:@"Imported snapshot publication could not be synchronized.",@"outcomeUnknown":@YES,@"errorCode":@"outcome_unknown"}];return NO;}
            return POSIXFail(error,@"Imported snapshot publication could not be synchronized.");
        }
        [self recordIndexManifest:verified fingerprint:verifiedPayloads[@"fingerprint"] status:nil];
        directory.indexCanCommit=YES;
        return YES;
    } @finally{if(candidate>=0)close(candidate);if(snapshots>=0)close(snapshots);if(stageFD>=0)close(stageFD);if(source>=0)close(source);if(stage&&directory&&!keepStage){RemoveChild(directory.fd,stage.fileSystemRepresentation,nil,NULL);if(published)fsync(directory.fd);}[self finishIndexDirectory:directory failure:(error ? *error : nil)];}
}
- (BOOL)recheckBundle:(NSString *)bundleID idfv:(NSString *)idfv error:(NSError **)error {
    SHDWStateDirectory *operationDirectory = nil;
    @try {
        if (error) *error = nil; NSString *canonical = UUIDValue(idfv); if (!canonical) return FailCode(error,@"invalid_request",@"Invalid snapshot identity.");
        SHDWStateDirectory *directory = operationDirectory = [self directory:bundleID create:NO exclusive:NO missing:NULL error:error]; if (!directory) return NO;
        NSDictionary *pending = [self pending:directory error:error];
        if (!pending) return NO;
        if (RotationPending(pending) || (StateImportPending(pending) && Same(pending[@"idfv"], canonical)))
            return FailCode(error, @"restore_pending", @"Finish the pending operation before verifying this backup.");
        NSDictionary *manifest = [self manifest:bundleID idfv:canonical directory:directory verify:NO error:error];
        if (!manifest || ![self accessManifest:manifest error:error]) return NO;
        manifest = [self manifest:bundleID idfv:canonical directory:directory verify:YES error:error];
        return manifest && [self payloads:manifest directory:directory error:error] && [self checkDirectory:directory error:error];
    } @finally { [self finishIndexDirectory:operationDirectory failure:(error ? *error : nil)]; }
}
- (BOOL)editBundle:(NSString *)bundleID idfv:(NSString *)idfv metadata:(NSDictionary *)metadata error:(NSError **)error {
    SHDWStateDirectory *operationDirectory = nil;
    @try {
        if (error) *error = nil; if (!metadata) return FailCode(error,@"invalid_request",@"Snapshot name and note are required."); NSString *canonical = UUIDValue(idfv); NSDictionary *display = Metadata(metadata, bundleID ?: @"", error); if (!canonical || !display) return display ? FailCode(error,@"invalid_request",@"Invalid snapshot identity.") : NO;
        SHDWStateDirectory *directory = operationDirectory = [self directory:bundleID create:NO exclusive:YES missing:NULL error:error]; if (!directory) return NO;
        NSDictionary *pending = [self pending:directory error:error]; if (!pending) return NO; if (RotationPending(pending) || Same(pending[@"idfv"], canonical)) return FailCode(error,@"restore_pending",@"The pending restoration source cannot be edited.");
        NSMutableDictionary *manifest = [[self previousActiveManifest:bundleID idfv:canonical directory:directory error:error] mutableCopy]; if (!manifest || ![self accessManifest:manifest error:error]) return NO; [manifest addEntriesFromDictionary:display];
        if (![self checkDirectory:directory error:error]) return NO;
        int fd = openat(directory.snapshots, canonical.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC); if (fd < 0) return POSIXFail(error, @"Cannot open the snapshot.");
        CollectAbandonedSnapshots(directory.fd);
        if(![self prepareIndexMutation:directory error:error]){close(fd);return NO;}
        BOOL success = WritePlistAt(fd, @"manifest.plist", manifest, error); close(fd);
        if(success) { [self recordIndexManifest:manifest fingerprint:nil status:nil]; directory.indexCanCommit=YES; }
        return success;
    } @finally { [self finishIndexDirectory:operationDirectory failure:(error ? *error : nil)]; }
}
- (BOOL)editBusinessBundle:(NSString *)bundleID idfv:(NSString *)idfv business:(NSDictionary *)business error:(NSError **)error {
    if (error) *error = nil;
    NSString *reason = SHDWAppStateBusinessError(business);
    NSString *canonical = UUIDValue(idfv);
    if (reason || !BundleValue(bundleID) || !canonical)
        return FailCode(error, @"invalid_request", reason ?: @"Invalid snapshot identity.");
    SHDWAppStateIndex *index = nil;
    SHDWStateDirectory *directory = nil;
    @try {
        if (![self checkRoot:error]) return NO;
        index = [[SHDWAppStateIndex alloc] initWithRoot:self.root ownerUID:self.ownerUID ownerGID:self.ownerGID error:error];
        if (!index || ![self migrateIndex:index error:error]) return NO;
        directory = [self directory:bundleID create:NO exclusive:NO missing:NULL error:error];
        if (!directory) return NO;
        NSDictionary *pending = [self pending:directory error:error];
        if (!pending) return NO;
        if (RotationPending(pending) || Same(pending[@"idfv"], canonical))
            return FailCode(error, @"restore_pending", @"The pending restoration source cannot be edited.");
        NSDictionary *manifest = [self previousActiveManifest:bundleID idfv:canonical directory:directory error:error];
        if (!manifest || ![self accessManifest:manifest error:error] || ![self checkDirectory:directory error:error]) return NO;
        NSMutableDictionary *values = [@{@"businessStatus":business[@"businessStatus"], @"businessNote":business[@"businessNote"]} mutableCopy];
        if (business[@"orderedAt"])
            values[@"orderedAt"] = [NSDate dateWithTimeIntervalSince1970:[business[@"orderedAt"] doubleValue]];
        return [index setBusiness:values bundle:bundleID idfv:canonical error:error];
    } @finally {
        [directory releaseLock];
        [index close];
    }
}
- (BOOL)setDeleteLockedBundle:(NSString *)bundleID idfv:(NSString *)idfv locked:(BOOL)locked error:(NSError **)error {
    SHDWStateDirectory *directory = nil;
    @try {
        if (error) *error = nil;
        NSString *canonical = UUIDValue(idfv);
        if (!canonical) return FailCode(error,@"invalid_request",@"Invalid snapshot identity.");
        if (self.requester && !Same(self.requester,@"phone")) return FailCode(error,@"ownership_conflict",@"Only the phone owner can change the deletion lock.");
        directory = [self directory:bundleID create:NO exclusive:YES missing:NULL error:error]; if (!directory) return NO;
        NSDictionary *pending = [self pending:directory error:error];
        if (!pending) return NO;
        if (RotationPending(pending) || Same(pending[@"idfv"], canonical)) return FailCode(error, @"restore_pending", @"Finish switching environments before changing the lock.");
        NSMutableDictionary *manifest = [[self previousActiveManifest:bundleID idfv:canonical directory:directory error:error] mutableCopy];
        if (!manifest || ![self accessManifest:manifest error:error]) return NO;
        manifest[@"deleteLocked"] = locked ? @YES : @NO;
        if (![self checkDirectory:directory error:error]) return NO;
        int fd = openat(directory.snapshots, canonical.fileSystemRepresentation, O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
        if (fd < 0) return POSIXFail(error,@"Cannot open the snapshot.");
        if (![self prepareIndexMutation:directory error:error]) { close(fd); return NO; }
        BOOL success = WritePlistAt(fd,@"manifest.plist",manifest,error); close(fd);
        if (success) { [self recordIndexManifest:manifest fingerprint:nil status:nil]; directory.indexCanCommit=YES; }
        return success;
    } @finally { [self finishIndexDirectory:directory failure:(error ? *error : nil)]; }
}
- (BOOL)deleteBundle:(NSString *)bundleID idfv:(NSString *)idfv error:(NSError **)error {
    SHDWStateDirectory *operationDirectory = nil;
    @try {
        if (error) *error = nil; NSString *canonical = UUIDValue(idfv); if (!canonical) return FailCode(error,@"invalid_request",@"Invalid snapshot identity.");
        SHDWStateDirectory *directory = operationDirectory = [self directory:bundleID create:NO exclusive:YES missing:NULL error:error]; if (!directory) return NO;
        NSDictionary *pending = [self pending:directory error:error]; if (!pending) return NO; if (RotationPending(pending) || Same(pending[@"idfv"], canonical)) return FailCode(error,@"restore_pending",@"The pending restoration source cannot be deleted.");
        if (![self checkDirectory:directory error:error]) return NO;
        int selectedFD = openat(directory.snapshots, canonical.fileSystemRepresentation, O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
        if (selectedFD < 0) return POSIXFail(error,@"Cannot inspect deletion ownership.");
        NSDictionary *selected = nil;
        @try { selected = ReadPlistAt(selectedFD,@"manifest.plist",self.ownerUID,self.ownerGID,error); }
        @finally { close(selectedFD); }
        if (![selected isKindOfClass:NSDictionary.class]) return FailCode(error,@"invalid_archive",@"Cannot determine the damaged backup's owner.");
        if (![self accessManifest:selected error:error]) return NO;
        NSDictionary *entry = [directory.index entryForBundle:bundleID idfv:canonical error:error];
        if (!entry || (error && *error)) return NO;
        if (!Same(entry[@"businessStatus"], @"dead"))
            return FailCode(error, @"backup_not_dead", @"Only backups marked as Dead account can be deleted.");
        CollectAbandonedSnapshots(directory.fd);
        NSString *tombstone = [@".delete-" stringByAppendingString:NSUUID.UUID.UUIDString];
        if(![self prepareIndexMutation:directory error:error])return NO;
        if (renameat(directory.snapshots, canonical.fileSystemRepresentation, directory.fd, tombstone.fileSystemRepresentation)) return POSIXFail(error, @"Cannot remove the snapshot from the catalog.");
        if (fsync(directory.snapshots) || fsync(directory.fd)) return POSIXFail(error, @"Cannot synchronize snapshot deletion.");
        [self removeIndexBundle:bundleID idfv:canonical];
        directory.indexCanCommit=YES;
        // Publication is already removed atomically. Interrupted physical cleanup
        // remains outside the catalog and is retried by the next writer.
        RemoveChild(directory.fd, tombstone.fileSystemRepresentation, nil, NULL);
        return YES;
    } @finally { [self finishIndexDirectory:operationDirectory failure:(error ? *error : nil)]; }
}
- (NSDictionary *)ownershipAction:(NSString *)action bundle:(NSString *)bundleID idfv:(NSString *)idfv error:(NSError **)error {
    SHDWStateDirectory *directory = nil; int fd = -1;
    @try {
        if (error) *error = nil;
        NSString *canonical = UUIDValue(idfv);
        if (!canonical) { FailCode(error,@"invalid_request",@"Invalid snapshot identity."); return nil; }
        BOOL changing = !Same(action,@"ownership");
        directory = [self directory:bundleID create:NO exclusive:changing missing:NULL error:error]; if (!directory) return nil;
        NSDictionary *manifest = [self manifest:bundleID idfv:canonical directory:directory verify:NO error:error]; if (!manifest) return nil;
        NSString *owner = [self ownerOfManifest:manifest error:error]; if (!owner) return nil;
        if (changing) {
            NSDictionary *pending = [self pending:directory error:error]; if (!pending) return nil;
            if (pending.count) { FailCode(error,@"restore_pending",@"Finish the pending restoration before changing ownership."); return nil; }
            if (Same(action,@"claim")) {
                NSString *current = self.currentIdentityProvider ? self.currentIdentityProvider(bundleID) : nil;
                if (!self.currentIdentityProvider) {
                    NSDictionary *context = [self target:bundleID error:error]; if (!context) return nil;
                    current = [self.backend currentVendorIdentifierForTarget:context[@"target"] error:error];
                }
                if (!UUIDValue(current)) { if (error && !*error) Fail(error,@"Cannot read the current application IDFV."); return nil; }
                if (Same(UUIDValue(current),canonical)) { FailCode(error,@"active_environment",@"The active environment belongs to the phone."); return nil; }
            }
            NSString *next = Same(action,@"claim") ? @"rv" : @"phone";
            if (!Same(owner,next)) {
                NSMutableDictionary *updated = [manifest mutableCopy]; updated[@"owner"] = next;
                fd = openat(directory.snapshots, canonical.fileSystemRepresentation, O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
                if (fd < 0) { POSIXFail(error,@"Cannot open ownership metadata."); return nil; }
                if (![self checkDirectory:directory error:error]) return nil;
                if(![self prepareIndexMutation:directory error:error])return nil;
                if (!WritePlistAt(fd,@"manifest.plist",updated,error)) {
                    if (error && *error) {
                        NSMutableDictionary *info=[(*error).userInfo mutableCopy];info[@"outcomeUnknown"]=@YES;
                        info[@"errorCode"]=@"outcome_unknown";
                        *error=[NSError errorWithDomain:(*error).domain code:(*error).code userInfo:info];
                    }
                    return nil;
                }
                [self recordIndexManifest:updated fingerprint:nil status:nil];
                owner = next;
            }
        }
        directory.indexCanCommit=YES;
        return @{@"idfv":canonical,@"owner":owner};
    } @finally { if (fd >= 0) close(fd); [self finishIndexDirectory:directory failure:(error ? *error : nil)]; }
}
- (NSDictionary *)ownershipBundle:(NSString *)bundleID idfv:(NSString *)idfv error:(NSError **)error {
    return [self ownershipAction:@"ownership" bundle:bundleID idfv:idfv error:error];
}
- (NSDictionary *)claimBundle:(NSString *)bundleID idfv:(NSString *)idfv error:(NSError **)error {
    return [self ownershipAction:@"claim" bundle:bundleID idfv:idfv error:error];
}
- (NSDictionary *)releaseBundle:(NSString *)bundleID idfv:(NSString *)idfv error:(NSError **)error {
    return [self ownershipAction:@"release" bundle:bundleID idfv:idfv error:error];
}
- (BOOL)verifyRestoredPayloads:(NSDictionary *)payloads context:(NSDictionary *)context directory:(SHDWStateDirectory *)directory identifiers:(NSSet *)ids error:(NSError **)error {
    NSDictionary *target = context[@"target"];
    [self event:@"restore" stage:@"recheck"];
    NSArray *actualRecords = [self.backend captureKeychainForTarget:target error:error];
    NSDictionary *preferences = [self.backend capturePreferencesForTarget:target error:error];
    if (!actualRecords || !preferences || !Same(LogicalPreferences(payloads[@"preferences"]), LogicalPreferences(preferences)) || ![self records:actualRecords equal:payloads[@"keychain"]]) {
        if (error && !*error) Fail(error, @"Restored data or credentials did not pass verification."); return NO;
    }
    if (![self guard:context directory:directory refresh:YES error:error]) return NO;
    BOOL inspectedExtraContainer = NO;
    for (NSString *identifier in target[@"containers"]) if (![ids containsObject:identifier]) {
        inspectedExtraContainer = YES;
        NSString *path = target[@"containers"][identifier]; __block NSError *enumerationError = nil;
        NSDirectoryEnumerator *entries = [NSFileManager.defaultManager enumeratorAtURL:[NSURL fileURLWithPath:path isDirectory:YES] includingPropertiesForKeys:nil options:0 errorHandler:^BOOL(NSURL *url, NSError *failure) { (void)url; enumerationError = failure; return NO; }];
        if (!entries) return Fail(error, @"Cannot verify an additional application container.");
        for (NSURL *url in entries) {
            NSString *relative = [url.path substringFromIndex:path.length + 1]; struct stat info;
            if (lstat(url.path.fileSystemRepresentation, &info)) return POSIXFail(error, @"Cannot inspect an additional application container.");
            if (MetadataName(relative.fileSystemRepresentation)) { if (S_ISREG(info.st_mode)) continue; }
            else if (S_ISDIR(info.st_mode) && [@[@"Documents", @"Library", @"Library/Caches", @"Library/Preferences", @"Library/Preferences/ByHost", @"tmp"] containsObject:relative]) continue;
            else if (EmptyPreferenceArtifact(path, relative, info)) continue;
            return Fail(error, @"An additional application container contains unexpected data after restoration.");
        }
        if (enumerationError) { if (error) *error = enumerationError; return NO; }
    }
    return !inspectedExtraContainer || [self guard:context directory:directory refresh:YES error:error];
}
- (BOOL)verifyRestoredFingerprint:(NSDictionary *)expected context:(NSDictionary *)context error:(NSError **)error {
    NSDictionary *actual = [self fingerprint:context error:error];
    if (actual && Same(actual[@"data"], expected[@"data"]) && Same(actual[@"configuration"], expected[@"configuration"]) && (!expected[@"resetBaseline"] || SHDWFingerprintResetBaselineTimesEqual(actual[@"resetBaseline"], expected[@"resetBaseline"])) && [actual[@"locked"] boolValue]) return YES;
    if (error && !*error) Fail(error, @"Restored fingerprint did not pass verification."); return NO;
}
#include "StateRotation.inc"

- (NSDictionary *)restoreBundle:(NSString *)bundleID idfv:(NSString *)idfv saveCurrent:(BOOL)saveCurrent error:(NSError **)error {
    SHDWStateDirectory *operationDirectory = nil;
    @try {
        if (error) *error = nil; BOOL mutated = NO, restored = NO, indexStarted = NO; NSDictionary *recovery = nil;
        @try {
            NSString *canonical = UUIDValue(idfv); if (!canonical) { FailCode(error,@"invalid_request",@"Invalid snapshot identity."); return nil; }
            SHDWStateDirectory *directory = operationDirectory = [self directory:bundleID create:NO exclusive:YES missing:NULL error:error]; if (!directory) return nil;
            NSDictionary *pending = [self pending:directory error:error]; if (!pending) return nil;
            if (pending.count && (!Same(pending[@"idfv"], canonical) || saveCurrent)) { FailCode(error,@"restore_pending",@"Retry the pending source without saving the incomplete current state."); return nil; }
            if (self.requester && !Same(self.requester,@"phone")) { FailCode(error,@"ownership_conflict",@"Return ownership to the phone before restoring."); return nil; }
            if (ResetParking(pending)) {
                NSDictionary *context = [self target:bundleID error:error];
                recovery = pending; mutated = YES;
                if (!context || ![self stopForTransfer:context directory:directory error:error]) return nil;
                NSString *current = UUIDValue([self.backend currentVendorIdentifierForTarget:context[@"target"] error:error]);
                if (!Same(current, canonical)) {
                    if (error && !*error) FailCode(error, @"idfv_mismatch", @"The active IDFV changed during backup and clean.");
                    return nil;
                }
                if (![self finishResetParking:[pending mutableCopy] context:context directory:directory error:error]) return nil;
                pending = [self pending:directory error:error];
                if (!pending) return nil;
            }
            if (RotationPending(pending)) {
                NSDictionary *result = [self rotateDirectory:directory source:canonical manifest:nil pending:pending saveCurrent:NO error:error];
                restored = result != nil;
                return result;
            }
            recovery = pending.count ? pending : nil; mutated = pending.count > 0;
            NSDictionary *manifest = [self manifest:bundleID idfv:canonical directory:directory verify:NO error:error];
            if (!manifest || ![self accessManifest:manifest error:error]) return nil;
            BOOL tree = Same(manifest[@"archiveInfo"][@"format"], @"directory");
            BOOL expand = !pending.count && self.usesDirectoryBackups && !tree;
            if (tree || expand) {
                if (pending.count && (![pending[@"resetRecovery"] boolValue] ||
                    !Same(pending[@"archiveSHA"], DataPayloadHash(manifest[@"archiveInfo"], error)) ||
                    !Same(pending[@"stateArchiveSHA"], manifest[@"stateArchiveInfo"][@"sha256"]))) {
                    if (error && !*error) Fail(error, @"The directory reset recovery source changed.");
                    return nil;
                }
                NSDictionary *result = [self rotateDirectory:directory source:canonical manifest:manifest pending:pending saveCurrent:saveCurrent error:error];
                restored = result != nil;
                return result;
            }
            manifest = [self manifest:bundleID idfv:canonical directory:directory verify:YES error:error];
            if (!manifest) return nil;
            if (pending.count && (!Same(pending[@"archiveSHA"], manifest[@"archiveInfo"][@"sha256"]) || !Same(pending[@"stateArchiveSHA"], manifest[@"stateArchiveInfo"][@"sha256"]))) { Fail(error, @"The restoration source changed."); return nil; }
            NSDictionary *payloads = [self payloads:manifest directory:directory error:error]; if (!payloads) return nil;
            NSDictionary *context = [self target:bundleID error:error]; if (!context) return nil;
            NSDictionary *target = context[@"target"];
            NSString *currentIDFV = [self.backend currentVendorIdentifierForTarget:target error:error];
            if (![currentIDFV isKindOfClass:NSString.class]) { if (error && !*error) Fail(error, @"Cannot read the current application IDFV."); return nil; }
            NSString *activeID = UUIDValue(currentIDFV);
            BOOL sameIdentity = Same(activeID, canonical);
            BOOL resettingRecovery = pending.count && [pending[@"resetRecovery"] boolValue];
            BOOL finalizing = sameIdentity && pending.count && [@[@"identity-pending", @"identity-committed"] containsObject:pending[@"phase"]] && (!resettingRecovery || Same(pending[@"phase"],@"identity-committed"));
            if (sameIdentity && !finalizing && !resettingRecovery) { FailCode(error,@"active_environment", @"This backup belongs to the current IDFV and cannot be restored."); return nil; }
            if (!pending.count && activeID) {
                NSDictionary *previous = nil;
                if (![self checkActiveSnapshot:activeID directory:directory previous:&previous error:error]) return nil;
                if (!saveCurrent && previous) {
                    FailCode(error, @"backup_required", @"Back up the current environment before restoring another backup.");
                    return nil;
                }
            }
            NSMutableDictionary *roots = [NSMutableDictionary new]; NSMutableSet *ids = [NSMutableSet new];
            for (NSString *prefix in manifest[@"roots"]) {
                NSString *identifier = manifest[@"roots"][prefix][@"containerID"];
                if ([ids containsObject:identifier]) { Fail(error, @"Snapshot container identities are duplicated."); return nil; }
                if (!target[@"containers"][identifier]) { Fail(error, [NSString stringWithFormat:@"The snapshot container %@ has no authorized destination in the installed application.", identifier]); return nil; }
                [ids addObject:identifier]; char *physical = realpath([target[@"containers"][identifier] fileSystemRepresentation], NULL);
                if (!physical) { Fail(error, @"A restoration container is unavailable."); return nil; } roots[prefix] = @(physical); free(physical);
            }
            if(![self prepareIndexMutation:directory error:error])return nil;
            indexStarted = YES;
            [self recordIndexManifest:manifest fingerprint:payloads[@"fingerprint"] status:SHDWBackupStatusRestoring];
            [self event:@"restore" stage:@"stop"];
            if (![self stopForTransfer:context directory:directory error:error] ||
                ![self.backend validateKeychain:payloads[@"keychain"] target:target error:error] || ![self.backend validateFingerprint:payloads[@"fingerprint"] target:target error:error] || ![self.backend validatePreferences:payloads[@"preferences"] target:target error:error]) return nil;
            CollectAbandonedSnapshots(directory.fd);
            if (finalizing) {
                // This path never clears or restores application state. It only
                // verifies the already committed state before releasing pending.
                if (![self.backend flushPreferencesForTarget:target error:error] ||
                    ![self verifyRestoredPayloads:payloads context:context directory:directory identifiers:ids error:error] ||
                    ![SHDWStateArchive synchronizeRoots:context[@"roots"] progress:[self archiveProgressForPhase:@"restore"] error:error] ||
                    ![self verifyRestoredFingerprint:payloads[@"fingerprint"] context:context error:error]) return nil;
            } else {
                if (saveCurrent) {
                    NSDictionary *live = [self fingerprint:context error:error]; if (!live) return nil;
                    if (Same(live[@"data"][@"VendorIdentifier"], canonical)) { Fail(error, @"Saving the current state would overwrite the selected restoration source. Restore without saving it instead."); return nil; }
                    if (![self backupStoppedContext:context metadata:nil directory:directory active:live[@"data"][@"VendorIdentifier"] error:error] ||
                        ![self.backend waitForStoppedTarget:target duration:1.0 error:error]) return nil;
                }
                if (![self guard:context directory:directory refresh:YES error:error] || ![self.backend flushPreferencesForTarget:target error:error] || ![self guard:context directory:directory refresh:YES error:error]) return nil;
                NSMutableDictionary *source = [@{ @"format": manifest[@"format"], @"bundleID": bundleID, @"idfv": canonical, @"archiveSHA": manifest[@"archiveInfo"][@"sha256"], @"date": NSDate.date, @"phase":resettingRecovery?@"resetting":@"restoring" } mutableCopy];
                source[@"stateArchiveSHA"] = manifest[@"stateArchiveInfo"][@"sha256"];
                if(resettingRecovery)source[@"resetRecovery"]=@YES;
                recovery = source;
                if (!WritePlistAt(directory.fd, @"pending.plist", recovery, error)) return nil;
                SHDWStateProgress progress = [self archiveProgressForPhase:@"restore"];
                [self event:@"restore" stage:@"keychain"];
                if (![self guard:context directory:directory refresh:YES error:error]) return nil;
                mutated = YES; if (![self.backend restoreKeychain:payloads[@"keychain"] target:target error:error]) return nil;
                for (NSString *identifier in target[@"containers"]) {
                    [self event:@"restore" stage:@"clear"];
                    if (![self guard:context directory:directory refresh:YES error:error]) return nil;
                    int fd = open([target[@"containers"][identifier] fileSystemRepresentation], O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC); if (fd < 0) { POSIXFail(error, @"Cannot open the restoration container."); return nil; }
                    BOOL cleared = NO; @try { cleared = ClearDirectory(fd, YES, progress, error); } @finally { close(fd); } if (!cleared) return nil;
                }
                // Persist removals and allow delayed writers to drain before
                // creating the target's files. Never delete newly appearing data.
                if (![SHDWStateArchive synchronizeRoots:context[@"roots"] progress:progress error:error] ||
                    ![self.backend waitForStoppedTarget:target duration:1.0 error:error] ||
                    ![self guard:context directory:directory refresh:YES error:error]) return nil;
                for (NSString *identifier in target[@"containers"]) {
                    int fd = open([target[@"containers"][identifier] fileSystemRepresentation], O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
                    if (fd < 0) { POSIXFail(error, @"Cannot inspect the cleared restoration container."); return nil; }
                    BOOL empty = NO; @try { empty = VerifyClearedDirectory(fd, error); } @finally { close(fd); } if (!empty) return nil;
                }
                NSString *archive = [[directory.path stringByAppendingPathComponent:@"snapshots"] stringByAppendingPathComponent:[canonical stringByAppendingPathComponent:@"data.tar.zst"]];
                if (![self guard:context directory:directory refresh:YES error:error] || ![SHDWStateArchive restorePath:archive info:manifest[@"archiveInfo"] roots:roots progress:progress error:error]) return nil;
                // Make restored bytes durable before settling and replaying preferences.
                // Live files may change after extraction; archive integrity was checked above.
                if (![SHDWStateArchive synchronizeRoots:context[@"roots"] progress:progress error:error] ||
                    ![self.backend waitForStoppedTarget:target duration:1.0 error:error]) return nil;
                [self event:@"restore" stage:@"preferences"];
                if (![self guard:context directory:directory refresh:YES error:error] || ![self.backend restorePreferences:payloads[@"preferences"] target:target error:error] || ![self.backend flushPreferencesForTarget:target error:error]) return nil;
                if (![self verifyRestoredPayloads:payloads context:context directory:directory identifiers:ids error:error]) return nil;
                // Preference replay can create files after extraction; use one barrier
                // after all data writes, including directories created implicitly.
                // Persist all current destinations before committing the identity.
                if (![SHDWStateArchive synchronizeRoots:context[@"roots"] progress:progress error:error] ||
                    ![self guard:context directory:directory refresh:YES error:error]) return nil;
                source[@"phase"] = @"identity-pending";
                [self recordIndexStatus:SHDWBackupStatusIdentityPending bundle:bundleID idfv:canonical];
                if (!WritePlistAt(directory.fd, @"pending.plist", source, error)) return nil;
                [self event:@"restore" stage:@"fingerprint"];
                if (![self guard:context directory:directory refresh:YES error:error] || ![self.backend restoreFingerprint:payloads[@"fingerprint"] target:target error:error]) return nil;
                source[@"phase"] = @"identity-committed";
                [self recordIndexStatus:SHDWBackupStatusIdentityCommitted bundle:bundleID idfv:canonical];
                if (!WritePlistAt(directory.fd, @"pending.plist", source, error) || ![self guard:context directory:directory refresh:YES error:error] || ![self verifyRestoredFingerprint:payloads[@"fingerprint"] context:context error:error]) return nil;
            }
            if (![self guard:context directory:directory refresh:YES error:error] || unlinkat(directory.fd, "pending.plist", 0) || fsync(directory.fd)) { if (error && !*error) POSIXFail(error, @"Cannot complete the verified restoration."); return nil; }
            restored = YES;
            directory.indexCanCommit=YES;
            [self recordIndexStatus:SHDWBackupStatusRestored bundle:bundleID idfv:canonical];
            return @{ @"idfv": canonical, @"restored": @YES, @"locked": @YES, @"finalized":@(finalizing) };
        } @catch (NSException *exception) { Fail(error, exception.reason ?: @"Restoration failed."); return nil; }
        @finally {
            if (!restored) operationDirectory.indexCanCommit=NO;
            if (indexStarted && !restored) [self recordIndexStatus:SHDWBackupStatusRestoreFailed bundle:bundleID idfv:UUIDValue(idfv)];
            if (mutated && !restored) {
                if (error && !*error) Fail(error, @"Restoration failed before verification completed.");
                BOOL pendingRetained = YES; struct stat info;
                if (recovery && fstatat(operationDirectory.fd, "pending.plist", &info, AT_SYMLINK_NOFOLLOW)) pendingRetained = WritePlistAt(operationDirectory.fd, @"pending.plist", recovery, NULL);
                if (error && *error) { NSMutableDictionary *details = [(*error).userInfo mutableCopy]; details[@"stateMayBePartial"] = @YES; if (!pendingRetained) details[@"pendingPersistenceFailed"] = @YES; *error = [NSError errorWithDomain:(*error).domain code:(*error).code userInfo:details]; }
            }
        }
    } @finally { [self finishIndexDirectory:operationDirectory failure:(error ? *error : nil)]; }
}

@end
