#import "Cleaner.h"
#import "StateLimits.h"
#import "../AppState/Archive.h"
#import <Shadow/JBPath.h>
#import <Security/Security.h>
#import <LocalAuthentication/LocalAuthentication.h>
#import <CommonCrypto/CommonDigest.h>
#include <mach-o/loader.h>
#include <mach-o/fat.h>
#include <mach-o/dyld.h>
#include <libkern/OSByteOrder.h>
#include <sys/stat.h>
#include <sys/file.h>
#include <sys/wait.h>
#include <sys/sysctl.h>
#include <fcntl.h>
#include <dirent.h>
#include <unistd.h>
#include <signal.h>
#include <grp.h>
#include <dlfcn.h>
#include <errno.h>
#include <spawn.h>
#include <poll.h>
#include <time.h>
#import <objc/message.h>

static NSString *const Metadata = @".com.apple.mobile_container_manager.metadata.plist";
static NSString *const AppRoot = @"/private/var/containers/Bundle/Application";
static NSString *const DataRoot = @"/private/var/mobile/Containers/Data/Application";
static NSString *const PluginRoot = @"/private/var/mobile/Containers/Data/PluginKitPlugin";
static NSString *const GroupRoot = @"/private/var/mobile/Containers/Shared/AppGroup";
static NSString *const SessionRoot = @"/private/var/tmp/shadow-cleaner";
static BOOL mutated;
static NSString *failureStep;
static NSArray *remainingSteps;
static OSStatus keychainStatus;
static NSString *keychainClass;
static NSString *keychainPhase;
static NSUInteger keychainCount;
static NSMutableDictionary *keychainClassCounts;
static pid_t keychainParent;
static NSDictionary *failureDetails;

static NSString *stateFailureCode;
static void Fail(NSString *message) {
    @throw [NSException exceptionWithName:@"CleanupFailure" reason:message userInfo:stateFailureCode?@{@"errorCode":stateFailureCode}:nil];
}
static void Require(BOOL condition, NSString *message) { if (!condition) Fail(message); }
static void DataRemains(NSString *message) {
    @throw [NSException exceptionWithName:@"CleanupFailure" reason:message userInfo:@{@"errorCode":@"data_remaining"}];
}
static void InvalidSession(NSString *message) {
    @throw [NSException exceptionWithName:@"CleanupFailure" reason:message userInfo:@{@"errorCode":@"invalid_session"}];
}
static NSString *Canonical(NSString *path) {
    char value[PATH_MAX];
    Require(path.length && realpath(path.fileSystemRepresentation, value), @"Cannot resolve target path");
    return [NSString stringWithUTF8String:value];
}
static BOOL Inside(NSString *path, NSString *root) {
    return [path hasPrefix:[root stringByAppendingString:@"/"]];
}
static BOOL Identifier(NSString *value) {
    if (![value isKindOfClass:NSString.class] || !value.length || value.length > 255 || [value isEqual:@"."] || [value isEqual:@".."]) return NO;
    return [value rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_"] invertedSet]].location == NSNotFound;
}
static BOOL BundleIdentifier(NSString *value) {
    if (!Identifier(value)) return NO;
    NSArray *components = [value componentsSeparatedByString:@"."];
    if (components.count < 2) return NO;
    for (NSString *component in components) if (!component.length) return NO;
    return YES;
}
static BOOL ExecutableName(NSString *value) {
    return [value isKindOfClass:NSString.class] && value.length && value.length <= 255 &&
        ![value isEqual:@"."] && ![value isEqual:@".."] && ![value containsString:@"/"] &&
        [value rangeOfCharacterFromSet:[NSCharacterSet characterSetWithRange:NSMakeRange(0, 1)]].location == NSNotFound;
}
static NSArray *Children(NSString *path) {
    NSError *error = nil;
    NSArray *result = [NSFileManager.defaultManager contentsOfDirectoryAtPath:path error:&error];
    if (!result && error.code == NSFileReadNoSuchFileError) return @[];
    if (!result) {
        NSError *underlying = error.userInfo[NSUnderlyingErrorKey];
        failureDetails = @{@"path":path, @"domain":error.domain ?: @"", @"code":@(error.code),
            @"underlyingDomain":underlying.domain ?: @"", @"underlyingCode":@(underlying.code),
            @"uid":@(getuid()), @"euid":@(geteuid()), @"gid":@(getgid()), @"egid":@(getegid())};
    }
    Require(result != nil, @"Cannot enumerate target storage");
    return [result sortedArrayUsingSelector:@selector(compare:)];
}
static NSDictionary *ReadPlist(NSString *path) {
    struct stat info;
    Require(!lstat(path.fileSystemRepresentation, &info) && S_ISREG(info.st_mode) && info.st_size < 16 * 1024 * 1024, @"Invalid target metadata");
    NSDictionary *value = [NSDictionary dictionaryWithContentsOfFile:path];
    Require([value isKindOfClass:NSDictionary.class], @"Unreadable target metadata");
    return value;
}
static NSArray *InstalledApps(void) {
    NSMutableArray *result = [NSMutableArray new];
    for (NSString *uuid in Children(AppRoot)) {
        if (![[NSUUID alloc] initWithUUIDString:uuid]) continue;
        NSString *directory = [AppRoot stringByAppendingPathComponent:uuid];
        Require([Canonical(directory) isEqual:directory], @"Unexpected installed container alias");
        for (NSString *name in Children(directory)) {
            if (![name.pathExtension isEqual:@"app"]) continue;
            NSString *app = [directory stringByAppendingPathComponent:name];
            Require([Canonical(app) isEqual:app], @"Unexpected installed bundle alias");
            [result addObject:app];
        }
    }
    return result;
}
static NSArray *Bundles(NSString *app) {
    NSMutableArray *result = [NSMutableArray arrayWithObject:app];
    NSString *plugins = [app stringByAppendingPathComponent:@"PlugIns"];
    for (NSString *name in Children(plugins)) {
        if (![name.pathExtension isEqual:@"appex"]) continue;
        NSString *extension = [plugins stringByAppendingPathComponent:name];
        Require([Canonical(extension) isEqual:extension] && Inside(extension, app), @"Invalid extension bundle");
        [result addObject:extension];
    }
    return result;
}
static uint32_t BE32(const uint8_t *bytes) { uint32_t value; memcpy(&value, bytes, 4); return OSSwapBigToHostInt32(value); }
static uint64_t BE64(const uint8_t *bytes) { uint64_t value; memcpy(&value, bytes, 8); return OSSwapBigToHostInt64(value); }
#include "EntitlementDER.inc"
static NSDictionary *ReadExecutableEntitlements(NSString *path) {
    Require([Canonical(path) isEqual:path], @"Invalid executable alias");
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:NULL];
    Require(data.length >= sizeof(struct mach_header_64), @"Unreadable target signature");
    const uint8_t *bytes = data.bytes; NSUInteger length = data.length, base = 0, size = length;
    uint32_t magic; memcpy(&magic, bytes, 4);
    if (BE32(bytes) == FAT_MAGIC || BE32(bytes) == FAT_MAGIC_64) {
        BOOL wide = BE32(bytes) == FAT_MAGIC_64; uint32_t count = BE32(bytes + 4);
        Require(count <= 32 && length >= 8 + count * (wide ? 32 : 20), @"Invalid fat signature");
        BOOL found = NO;
        for (uint32_t i = 0; i < count; i++) {
            const uint8_t *arch = bytes + 8 + i * (wide ? 32 : 20);
            if (BE32(arch) != CPU_TYPE_ARM64) continue;
            uint64_t offset = wide ? BE64(arch + 8) : BE32(arch + 8);
            uint64_t extent = wide ? BE64(arch + 16) : BE32(arch + 12);
            Require(offset <= length && extent <= length - offset, @"Invalid architecture bounds");
            base = (NSUInteger)offset; size = (NSUInteger)extent; found = YES; break;
        }
        Require(found, @"Target has no supported executable architecture");
        memcpy(&magic, bytes + base, 4);
    }
    Require(magic == MH_MAGIC_64 && size >= sizeof(struct mach_header_64), @"Unsupported signature format");
    struct mach_header_64 header; memcpy(&header, bytes + base, sizeof(header));
    Require(header.ncmds < 4096 && header.sizeofcmds <= size - sizeof(header), @"Invalid executable commands");
    NSUInteger cursor = sizeof(header), end = cursor + header.sizeofcmds;
    for (uint32_t i = 0; i < header.ncmds; i++) {
        Require(cursor + sizeof(struct load_command) <= end, @"Invalid signature command");
        struct load_command command; memcpy(&command, bytes + base + cursor, sizeof(command));
        Require(command.cmdsize >= sizeof(command) && command.cmdsize <= end - cursor, @"Invalid signature command size");
        if (command.cmd == LC_CODE_SIGNATURE) {
            Require(command.cmdsize >= sizeof(struct linkedit_data_command), @"Invalid signature link");
            struct linkedit_data_command link; memcpy(&link, bytes + base + cursor, sizeof(link));
            Require(link.dataoff <= size && link.datasize <= size - link.dataoff && link.datasize >= 12, @"Invalid signature bounds");
            const uint8_t *blob = bytes + base + link.dataoff;
            Require(BE32(blob) == 0xfade0cc0 && BE32(blob + 4) <= link.datasize, @"Invalid signature blob");
            uint32_t blobLength = BE32(blob + 4), count = BE32(blob + 8);
            Require(count <= 4096 && 12 + (uint64_t)count * 8 <= blobLength, @"Invalid signature slots");
            NSDictionary *xmlValue = nil; const uint8_t *derBytes = NULL; NSUInteger derLength = 0;
            for (uint32_t j = 0; j < count; j++) {
                uint32_t slot = BE32(blob + 12 + j * 8);
                if (slot != 5 && slot != 7) continue;
                uint32_t offset = BE32(blob + 16 + j * 8);
                Require(offset <= blobLength && blobLength - offset >= 8, @"Invalid entitlement bounds");
                uint32_t extent = BE32(blob + offset + 4);
                Require(BE32(blob + offset) == (slot == 5 ? 0xfade7171 : 0xfade7172) && extent >= 8 && extent <= blobLength - offset, @"Invalid entitlement blob");
                if (slot == 7) { Require(!derBytes, @"Duplicate signed entitlements"); derBytes = blob + offset + 8; derLength = extent - 8; continue; }
                Require(!xmlValue, @"Duplicate signed entitlements");
                NSData *xml = [NSData dataWithBytes:blob + offset + 8 length:extent - 8];
                id value = [NSPropertyListSerialization propertyListWithData:xml options:0 format:NULL error:NULL];
                Require([value isKindOfClass:NSDictionary.class], @"Unreadable signed entitlements");
                xmlValue = value;
            }
            // Preserve the existing XML path; DER fills the previously unsupported DER-only case.
            if (xmlValue) return xmlValue;
            return derBytes ? DEREntitlements(derBytes, derLength) : @{};
        }
        cursor += command.cmdsize;
    }
    Fail(@"Target signature unavailable"); return nil;
}
static NSDictionary *ExecutableEntitlements(NSString *path) {
    @autoreleasepool { return ReadExecutableEntitlements(path); }
}

static NSDictionary *Entitlements(NSString *bundle) {
    NSDictionary *info = ReadPlist([bundle stringByAppendingPathComponent:@"Info.plist"]);
    NSString *name = info[@"CFBundleExecutable"];
    Require(ExecutableName(name), @"Invalid target executable");
    return ExecutableEntitlements([bundle stringByAppendingPathComponent:name]);
}
static NSArray *StringList(id value) {
    if (!value) return @[];
    Require([value isKindOfClass:NSArray.class], @"Invalid signed access groups");
    for (id item in value) Require(Identifier(item), @"Ambiguous signed access group");
    return value;
}
static NSArray *KeychainGroups(NSDictionary *entitlements) {
    // iOS grants the union of explicit groups, the app ID and App Groups.
    NSMutableOrderedSet *groups = [NSMutableOrderedSet orderedSetWithArray:StringList(entitlements[@"keychain-access-groups"])];
    NSString *applicationID = entitlements[@"application-identifier"];
    if (applicationID) { Require(Identifier(applicationID), @"Invalid signed application identifier"); [groups addObject:applicationID]; }
    [groups addObjectsFromArray:StringList(entitlements[@"com.apple.security.application-groups"])];
    return groups.array;
}
// Wildcards grant broad access; only exact identifiers claim a shared resource.
// Target deletion scopes continue to use the strict StringList validation.
static NSDictionary *ObservedGroups(id values) {
    Require([values isKindOfClass:NSArray.class], @"Invalid signed access groups");
    NSMutableArray *exact = [NSMutableArray new], *broad = [NSMutableArray new];
    for (id value in values) {
        Require([value isKindOfClass:NSString.class], @"Invalid signed access groups");
        BOOL wildcard = [value isEqual:@"*"] || ([value hasSuffix:@".*"] && Identifier([value substringToIndex:[value length] - 2]));
        Require(wildcard || Identifier(value), @"Ambiguous signed access group");
        [(wildcard ? broad : exact) addObject:value];
    }
    return @{@"exact":exact, @"broad":broad};
}
static NSDictionary *ObservedAccess(NSDictionary *entitlements) {
    NSMutableDictionary *result = [NSMutableDictionary new];
    NSMutableOrderedSet *keychain = [NSMutableOrderedSet new], *broad = [NSMutableOrderedSet new];
    @try {
        NSDictionary *access = ObservedGroups(entitlements[@"keychain-access-groups"] ?: @[]);
        [keychain addObjectsFromArray:access[@"exact"]]; [broad addObjectsFromArray:access[@"broad"]];
        if (entitlements[@"application-identifier"]) {
            NSDictionary *app = ObservedGroups(@[entitlements[@"application-identifier"]]);
            [keychain addObjectsFromArray:app[@"exact"]]; [broad addObjectsFromArray:app[@"broad"]];
        }
    } @catch (NSException *exception) { result[@"keychainIssue"] = exception.reason ?: @"Unreadable ownership"; }
    @try {
        NSDictionary *access = ObservedGroups(entitlements[@"com.apple.security.application-groups"] ?: @[]);
        result[@"groups"] = access[@"exact"]; result[@"broadGroups"] = access[@"broad"];
        [keychain addObjectsFromArray:access[@"exact"]]; [broad addObjectsFromArray:access[@"broad"]];
    } @catch (NSException *exception) { result[@"groupIssue"] = exception.reason ?: @"Unreadable ownership"; }
    result[@"keychain"] = keychain.array; result[@"broad"] = broad.array;
    return result;
}
static NSString *ValidateBundleIdentity(NSDictionary *info, NSDictionary *entitlements, NSString *mainID, NSString *team) {
    NSString *identifier = info[@"CFBundleIdentifier"], *applicationID = entitlements[@"application-identifier"];
    Require(BundleIdentifier(identifier) && ([identifier isEqual:mainID] || [identifier hasPrefix:[mainID stringByAppendingString:@"."]]), @"Extension is outside the selected application namespace");
    NSString *suffix = [@"." stringByAppendingString:identifier];
    Require([applicationID isKindOfClass:NSString.class] && [applicationID hasSuffix:suffix] && applicationID.length > suffix.length, @"Application identifier does not match its signed identity");
    NSString *prefix = [applicationID substringToIndex:applicationID.length - suffix.length];
    Require(Identifier(prefix) && ![prefix containsString:@"."], @"Invalid signed application identifier prefix");
    id signingTeam = entitlements[@"com.apple.developer.team-identifier"] ?: prefix;
    Require(Identifier(signingTeam) && ![signingTeam containsString:@"."] && (!team || [team isEqual:signingTeam]), @"Extension signing team does not match the selected application");
    return signingTeam;
}
static id RegisteredProxy(NSString *identifier, BOOL extension) {
    Class cls = NSClassFromString(extension ? @"LSPlugInKitProxy" : @"LSApplicationProxy");
    SEL selector = NSSelectorFromString(extension ? @"pluginKitProxyForIdentifier:" : @"applicationProxyForIdentifier:");
    Require([cls respondsToSelector:selector], @"System application registry is unavailable");
    id proxy = ((id(*)(id, SEL, id))objc_msgSend)(cls, selector, identifier);
    Require(proxy && [[proxy valueForKey:@"bundleIdentifier"] isEqual:identifier], @"Application is not registered with iOS");
    return proxy;
}
static NSDictionary *RegisteredContainer(NSURL *url, NSString *root, NSString *identifier) {
    Require([url isKindOfClass:NSURL.class] && url.isFileURL, @"System application container is unavailable");
    NSString *path = Canonical(url.path);
    Require([path.stringByDeletingLastPathComponent isEqual:root] && [[NSUUID alloc] initWithUUIDString:path.lastPathComponent], @"Unexpected system application container path");
    struct stat st;
    Require(!lstat(path.fileSystemRepresentation, &st) && S_ISDIR(st.st_mode) && !S_ISLNK(st.st_mode), @"System application container is unavailable");
    return @{@"path":path, @"identifier":identifier, @"device":@(st.st_dev), @"inode":@(st.st_ino)};
}
static NSString *Hash(id object) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:NSJSONWritingSortedKeys error:NULL];
    Require(data != nil, @"Cannot encode cleanup identity");
    unsigned char digest[CC_SHA256_DIGEST_LENGTH]; CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *result = [NSMutableString new]; for (NSUInteger i = 0; i < sizeof(digest); i++) [result appendFormat:@"%02x", digest[i]];
    return result;
}
static NSString *InstalledApplicationPath(NSString *identifier, id *proxy) {
    Require(BundleIdentifier(identifier) && ![identifier hasPrefix:@"com.apple."] && ![identifier hasPrefix:@"me.jjolano.shadow"], @"Protected or invalid application");
    id application = RegisteredProxy(identifier, NO);
    NSURL *bundleURL = [application valueForKey:@"bundleURL"];
    Require([bundleURL isKindOfClass:NSURL.class] && bundleURL.isFileURL, @"Application is not installed");
    NSString *app = Canonical(bundleURL.path);
    Require(Inside(app, AppRoot) && [app.pathExtension isEqual:@"app"], @"Unexpected installed application path");
    if (proxy) *proxy = application;
    return app;
}

static NSDictionary *Resolve(NSString *identifier) {
    id application = nil;
    NSString *app = InstalledApplicationPath(identifier, &application);
    NSArray *apps = InstalledApps();
    NSMutableSet *groups = [NSMutableSet new], *keychain = [NSMutableSet new];
    NSMutableArray *identifiers = [NSMutableArray new], *containers = [NSMutableArray new], *shared = [NSMutableArray new], *executables = [NSMutableArray new];
    NSMutableDictionary *groupURLs = [NSMutableDictionary new];
    NSMutableSet *keychainPrefixes = [NSMutableSet new];
    NSString *team = nil;
    for (NSString *bundle in Bundles(app)) {
        NSDictionary *info = ReadPlist([bundle stringByAppendingPathComponent:@"Info.plist"]);
        NSString *bid = info[@"CFBundleIdentifier"];
        Require(BundleIdentifier(bid) && ![identifiers containsObject:bid], @"Invalid or duplicate extension identifier"); [identifiers addObject:bid];
        NSDictionary *entitlements = Entitlements(bundle);
        team = ValidateBundleIdentity(info, entitlements, identifier, team);
        NSString *applicationID = entitlements[@"application-identifier"];
        [keychainPrefixes addObject:[applicationID substringToIndex:applicationID.length - bid.length - 1]];
        struct stat executableStat;
        NSString *executable = [bundle stringByAppendingPathComponent:info[@"CFBundleExecutable"]];
        Require(!stat(executable.fileSystemRepresentation, &executableStat) && S_ISREG(executableStat.st_mode), @"Invalid executable identity");
        [executables addObject:@{@"path":executable, @"inode":@(executableStat.st_ino), @"device":@(executableStat.st_dev), @"size":@(executableStat.st_size), @"modified":@(executableStat.st_mtime)}];
        [groups addObjectsFromArray:StringList(entitlements[@"com.apple.security.application-groups"])];
        [keychain addObjectsFromArray:KeychainGroups(entitlements)];
        BOOL extension = ![bid isEqual:identifier];
        id proxy = extension ? RegisteredProxy(bid, YES) : application;
        NSURL *registeredBundle = [proxy valueForKey:@"bundleURL"];
        Require([registeredBundle isKindOfClass:NSURL.class] && [Canonical(registeredBundle.path) isEqual:bundle], @"Application registration changed");
        NSURL *dataURL = [proxy valueForKey:@"dataContainerURL"];
        if (dataURL) [containers addObject:RegisteredContainer(dataURL, extension ? PluginRoot : DataRoot, bid)];
        NSDictionary *registeredGroups = [proxy valueForKey:@"groupContainerURLs"];
        Require(!registeredGroups || [registeredGroups isKindOfClass:NSDictionary.class], @"Cannot read registered application groups");
        for (NSString *group in StringList(entitlements[@"com.apple.security.application-groups"])) {
            NSURL *url = registeredGroups[group]; if (!url) continue;
            Require(!groupURLs[group] || [groupURLs[group] isEqual:url], @"Application group registration changed");
            groupURLs[group] = url;
        }
    }
    Require(containers.count > 0 && [containers[0][@"identifier"] isEqual:identifier], @"Application data container unavailable");
    NSMutableSet *sharedKeys = [NSMutableSet new], *sharedGroups = [NSMutableSet new];
    NSMutableDictionary *sharedKeychainOwners = [NSMutableDictionary new], *sharedGroupOwners = [NSMutableDictionary new];
    NSMutableArray *ownershipIssues = [NSMutableArray new], *groupOwnershipIssues = [NSMutableArray new], *broadAccess = [NSMutableArray new], *broadGroupAccess = [NSMutableArray new];
    for (NSString *other in apps) {
        if ([other isEqual:app]) continue;
        NSArray *otherBundles = Bundles(other);
        for (NSString *bundle in otherBundles) {
            NSString *claimedID = ReadPlist([bundle stringByAppendingPathComponent:@"Info.plist"])[@"CFBundleIdentifier"];
            Require(BundleIdentifier(claimedID) && ![identifiers containsObject:claimedID], @"Application identity is claimed by another installed bundle");
        }
        for (NSString *bundle in otherBundles) {
            NSString *bid = ReadPlist([bundle stringByAppendingPathComponent:@"Info.plist"])[@"CFBundleIdentifier"];
            NSDictionary *access;
            @try { access = ObservedAccess(Entitlements(bundle)); }
            @catch (NSException *exception) {
                NSDictionary *issue = @{@"bundleID":bid, @"reason":exception.reason ?: @"Unreadable ownership"};
                [ownershipIssues addObject:issue]; [groupOwnershipIssues addObject:issue]; continue;
            }
            if (access[@"keychainIssue"]) [ownershipIssues addObject:@{@"bundleID":bid, @"reason":access[@"keychainIssue"]}];
            if (access[@"groupIssue"]) {
                NSDictionary *issue = @{@"bundleID":bid, @"reason":access[@"groupIssue"]};
                [groupOwnershipIssues addObject:issue];
                if (groups.count) [ownershipIssues addObject:issue];
            }
            for (NSString *group in access[@"keychain"]) if ([keychain containsObject:group]) {
                [sharedKeys addObject:group];
                NSMutableArray *owners = sharedKeychainOwners[group];
                if (!owners) sharedKeychainOwners[group] = owners = [NSMutableArray new];
                if (![owners containsObject:bid]) [owners addObject:bid];
            }
            for (NSString *group in access[@"groups"]) if ([groups containsObject:group]) {
                [sharedGroups addObject:group];
                NSMutableArray *owners = sharedGroupOwners[group];
                if (!owners) sharedGroupOwners[group] = owners = [NSMutableArray new];
                if (![owners containsObject:bid]) [owners addObject:bid];
            }
            for (NSString *pattern in access[@"broadGroups"]) {
                BOOL relevant = [pattern isEqual:@"*"];
                NSString *prefix = [pattern substringToIndex:pattern.length - 1];
                for (NSString *group in groups) if ([group hasPrefix:prefix]) relevant = YES;
                if (relevant) [broadGroupAccess addObject:@{@"bundleID":bid, @"pattern":pattern}];
            }
            for (NSString *pattern in access[@"broad"]) {
                BOOL relevant = [pattern isEqual:@"*"];
                NSString *prefix = [pattern substringToIndex:pattern.length - 1];
                for (NSString *group in keychain) if ([group hasPrefix:prefix]) relevant = YES;
                if (relevant) [broadAccess addObject:@{@"bundleID":bid, @"pattern":pattern}];
            }
        }
    }
    BOOL keychainComplete = !ownershipIssues.count, groupComplete = !groupOwnershipIssues.count;
    for (NSString *group in [[groups allObjects] sortedArrayUsingSelector:@selector(compare:)]) {
        if (!groupComplete || [sharedGroups containsObject:group]) { [shared addObject:group]; continue; }
        if (groupURLs[group]) [containers addObject:RegisteredContainer(groupURLs[group], GroupRoot, group)];
    }
    struct stat bundleStat; Require(!stat(app.fileSystemRepresentation, &bundleStat), @"Unreadable installed application");
    NSDictionary *target = @{@"bundleID":identifier, @"bundlePath":app, @"identifiers":identifiers, @"team":team,
        @"keychainPrefixes":[[keychainPrefixes allObjects] sortedArrayUsingSelector:@selector(compare:)],
        @"containers":containers, @"executables":executables, @"appGroups":[[groups allObjects] sortedArrayUsingSelector:@selector(compare:)], @"keychainGroups":[[keychain allObjects] sortedArrayUsingSelector:@selector(compare:)],
        @"preservedSharedGroups":shared, @"sharedAppGroups":[[sharedGroups allObjects] sortedArrayUsingSelector:@selector(compare:)],
        @"sharedGroupOwners":sharedGroupOwners, @"broadAppGroupAccess":broadGroupAccess, @"sharedKeychainGroups":[[sharedKeys allObjects] sortedArrayUsingSelector:@selector(compare:)],
        @"sharedKeychainOwners":sharedKeychainOwners, @"ownershipComplete":@(keychainComplete && groupComplete),
        @"keychainOwnershipComplete":@(keychainComplete), @"groupOwnershipComplete":@(groupComplete),
        @"ownershipIssues":ownershipIssues, @"groupOwnershipIssues":groupOwnershipIssues, @"broadKeychainAccess":broadAccess, @"bundleInode":@(bundleStat.st_ino)};
    return @{@"target":target, @"token":Hash(target)};
}
static BOOL RemoveAt(int parent, const char *name) {
    if (!name || !name[0] || !strcmp(name, ".") || !strcmp(name, "..") || strchr(name, '/')) { errno = EINVAL; return NO; }
    struct stat st;
    if (fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW)) return errno == ENOENT;
    if (S_ISDIR(st.st_mode)) {
        int fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (fd < 0) return errno == ENOENT;
        DIR *directory = fdopendir(fd);
        if (!directory) { close(fd); return NO; }
        BOOL success = YES; struct dirent *entry;
        errno = 0;
        while ((entry = readdir(directory))) {
            if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
            if (!RemoveAt(fd, entry->d_name)) { success = NO; break; }
            errno = 0;
        }
        if (errno) success = NO;
        closedir(directory);
        if (!success) return NO;
    }
    if (unlinkat(parent, name, S_ISDIR(st.st_mode) ? AT_REMOVEDIR : 0)) return errno == ENOENT;
    mutated = YES;
    return YES;
}
// Container data is one location-based scope, including its caches, preferences,
// WebKit and receipts. Backed cleanup also preserves current installation data;
// recursive deletion remains fd-relative and never follows directory symlinks.
static void WalkContainer(int parent, NSString *relative, BOOL perform, BOOL preserveInstallData, NSUInteger *count) {
    int fd = dup(parent); Require(fd >= 0, @"Cannot duplicate container descriptor");
    DIR *directory = fdopendir(fd);
    if (!directory) { close(fd); Fail(@"Cannot inspect container"); }
    NSMutableArray *names = [NSMutableArray new]; struct dirent *entry; errno = 0;
    while ((entry = readdir(directory))) {
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        NSString *name = [NSString stringWithUTF8String:entry->d_name]; Require(name != nil, @"Invalid container entry");
        [names addObject:name]; errno = 0;
    }
    int scanError = errno; closedir(directory); Require(!scanError, @"Cannot enumerate container entries");
    for (NSString *name in names) {
        NSString *path = relative.length ? [relative stringByAppendingPathComponent:name] : name;
        if (SHDWContainerRegistration(path) || (preserveInstallData && SHDWCurrentInstallData(path))) continue;
        if ([path isEqual:@"Library"] || [path isEqual:@"tmp"] || [path isEqual:@"Documents"]) {
            int child = openat(parent, name.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            if (child < 0 && errno == ENOENT) continue;
            Require(child >= 0, @"Cannot open protected storage ancestor");
            @try { WalkContainer(child, path, perform, preserveInstallData, count); } @finally { close(child); }
            continue;
        }
        if (perform) {
            Require(RemoveAt(parent, name.fileSystemRepresentation), @"Unable to remove application data");
        } else {
            struct stat st;
            if (fstatat(parent, name.fileSystemRepresentation, &st, AT_SYMLINK_NOFOLLOW)) {
                if (errno == ENOENT) continue;
                Fail(@"Cannot inspect container entry");
            }
        }
        (*count)++;
    }
}
static int OpenCleanupContainer(NSDictionary *container) {
    int fd = open([container[@"path"] fileSystemRepresentation], O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    Require(fd >= 0, @"Cannot open application container");
    struct stat st;
    if (fstat(fd, &st) || st.st_ino != [container[@"inode"] unsignedLongLongValue] ||
        (uint64_t)st.st_dev != [container[@"device"] unsignedLongLongValue]) {
        close(fd);
        Fail(@"Container identity changed");
    }
    return fd;
}
static void ContainerStep(NSDictionary *target, NSString *step, BOOL perform, NSUInteger *count) {
    // Other UI steps own external directories, never subsets of this container.
    if (![step isEqual:@"files"]) return;
    for (NSDictionary *container in target[@"containers"]) {
        int fd = OpenCleanupContainer(container);
        @try {
            BOOL main = [container[@"identifier"] isEqual:target[@"bundleID"]];
            WalkContainer(fd, @"", perform, main && [target[@"preserveInstallData"] boolValue], count);
            if (perform && main) {
                for (NSString *name in @[@"Documents", @"Library", @"tmp"]) {
                    if (!mkdirat(fd, name.fileSystemRepresentation, 0755)) Require(!fchownat(fd, name.fileSystemRepresentation, 501, 501, AT_SYMLINK_NOFOLLOW), @"Cannot restore container ownership");
                    else Require(errno == EEXIST, @"Cannot restore application directories");
                }
            }
        } @finally { close(fd); }
    }
}
static void ExternalStep(NSDictionary *target, NSString *step, BOOL perform, NSUInteger *count) {
    NSArray *roots = [step isEqual:@"preferences"] ? @[@"Preferences", @"Preferences/ByHost", @"Caches", @"Saved Application State", @"SplashBoard/Snapshots"] : [step isEqual:@"web"] ? @[@"WebKit", @"HTTPStorages", @"Cookies"] : @[];
    for (NSString *rootName in roots) {
        NSString *root = [@"/private/var/mobile/Library" stringByAppendingPathComponent:rootName];
        int fd = open(root.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (fd < 0 && errno == ENOENT) continue;
        Require(fd >= 0, @"Cannot inspect application system storage");
        @try {
            for (NSString *bid in target[@"identifiers"]) {
                NSArray *names = [rootName isEqual:@"Preferences"] ? @[[bid stringByAppendingString:@".plist"]] :
                    [rootName isEqual:@"Cookies"] ? @[bid, [bid stringByAppendingString:@".binarycookies"]] :
                    [rootName isEqual:@"Saved Application State"] ? @[bid, [bid stringByAppendingString:@".savedState"]] : @[bid];
                if ([rootName isEqual:@"Preferences/ByHost"]) {
                    NSMutableArray *matches = [NSMutableArray new];
                    for (NSString *name in Children(root)) {
                        if (![name.pathExtension isEqual:@"plist"]) continue;
                        NSString *base = name.stringByDeletingPathExtension;
                        if ([[NSUUID alloc] initWithUUIDString:base.pathExtension] && [base.stringByDeletingPathExtension isEqual:bid]) [matches addObject:name];
                    }
                    names = matches;
                }
                for (NSString *name in names) {
                    struct stat st; if (fstatat(fd, name.fileSystemRepresentation, &st, AT_SYMLINK_NOFOLLOW)) { Require(errno == ENOENT, @"Cannot inspect application residual"); continue; }
                    (*count)++; if (perform) Require(RemoveAt(fd, name.fileSystemRepresentation), @"Unable to remove application residual");
                }
            }
        } @finally { close(fd); }
    }
}
// SpringBoard may publish a target snapshot after the main files step.
// Finalization removes only that target's snapshot and empty parents.
static void RemoveSnapshotAt(int root, NSString *identifier) {
    Require(BundleIdentifier(identifier), @"Invalid snapshot application identity");
    int library = -1, board = -1, snapshots = -1;
    @try {
        library = openat(root, "Library", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (library < 0 && errno == ENOENT) return;
        Require(library >= 0, @"Unsafe snapshot library ancestor");
        board = openat(library, "SplashBoard", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (board < 0 && errno == ENOENT) return;
        Require(board >= 0, @"Unsafe snapshot storage ancestor");
        snapshots = openat(board, "Snapshots", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (snapshots < 0 && errno == ENOENT) return;
        Require(snapshots >= 0, @"Unsafe snapshot directory");
        int scan = dup(snapshots); Require(scan >= 0, @"Cannot inspect snapshot directory");
        DIR *directory = fdopendir(scan);
        if (!directory) { close(scan); Fail(@"Cannot inspect snapshot directory"); }
        NSMutableArray *names = [NSMutableArray new]; struct dirent *entry; errno = 0;
        while ((entry = readdir(directory))) {
            NSString *name = [NSString stringWithUTF8String:entry->d_name];
            if ([name isEqual:identifier] || ([name hasPrefix:[identifier stringByAppendingString:@" - {"]] && [name hasSuffix:@"}"])) [names addObject:name];
            errno = 0;
        }
        int scanError = errno; closedir(directory); Require(!scanError, @"Cannot enumerate application snapshots");
        for (NSString *name in names) {
            struct stat st;
            if (fstatat(snapshots, name.fileSystemRepresentation, &st, AT_SYMLINK_NOFOLLOW)) { Require(errno == ENOENT, @"Cannot inspect application snapshot directory"); continue; }
            Require(S_ISDIR(st.st_mode), @"Unsafe application snapshot directory");
            Require(RemoveAt(snapshots, name.fileSystemRepresentation), @"Cannot remove application snapshots");
        }
        if (!unlinkat(board, "Snapshots", AT_REMOVEDIR)) mutated = YES;
        else Require(errno == ENOTEMPTY || errno == EEXIST || errno == ENOENT, @"Cannot remove empty snapshot directory");
        if (!unlinkat(library, "SplashBoard", AT_REMOVEDIR)) mutated = YES;
        else Require(errno == ENOTEMPTY || errno == EEXIST || errno == ENOENT, @"Cannot remove empty snapshot storage");
    } @finally { if (snapshots >= 0) close(snapshots); if (board >= 0) close(board); if (library >= 0) close(library); }
}
static void FinalizeSnapshots(NSDictionary *target, NSArray *steps) {
    if (![steps containsObject:@"files"]) return;
    for (NSDictionary *container in target[@"containers"]) {
        if (![target[@"identifiers"] containsObject:container[@"identifier"]]) continue;
        int fd = OpenCleanupContainer(container);
        @try {
            RemoveSnapshotAt(fd, container[@"identifier"]);
        } @finally { close(fd); }
    }
}
static void ValidateSession(NSDictionary *session, NSString *token) {
    NSTimeInterval age = NSDate.date.timeIntervalSince1970 - [session[@"created"] doubleValue];
    if (![session[@"token"] isEqual:token] || age < 0 || age >= 1800)
        InvalidSession(@"Cleanup session expired or step is out of order");
}
static void ValidateCompletedSession(NSDictionary *session, NSString *token, NSArray *selected, NSArray *order) {
    NSArray *steps = session[@"steps"];
    NSMutableArray *normalized = [NSMutableArray new];
    for (NSString *step in order) if ([selected containsObject:step]) [normalized addObject:step];
    NSUInteger helperCount = steps.count - ([steps containsObject:@"fingerprint"] ? 1 : 0);
    ValidateSession(session, token);
    if (!steps.count || ![normalized isEqual:steps] || selected.count != normalized.count ||
        [session[@"next"] unsignedIntegerValue] != helperCount)
        InvalidSession(@"Cleanup session incomplete or final scope changed");
}
static void BundleReceipts(NSDictionary *target, BOOL perform, NSUInteger *count) {
    for (NSString *bundle in Bundles(target[@"bundlePath"])) {
        int root = open(bundle.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        Require(root >= 0, @"Cannot inspect bundle receipt");
        @try {
            for (NSString *name in @[@"StoreKit", @"_MASReceipt"]) {
                int directory = openat(root, name.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
                if (directory < 0 && errno == ENOENT) continue;
                Require(directory >= 0, @"Invalid bundle receipt directory");
                @try {
                    struct stat st;
                    if (fstatat(directory, "receipt", &st, AT_SYMLINK_NOFOLLOW)) { Require(errno == ENOENT, @"Cannot inspect receipt file"); continue; }
                    Require(S_ISREG(st.st_mode) && st.st_nlink == 1, @"Invalid bundle receipt file");
                    (*count)++;
                    if (perform) {
                        if (!unlinkat(directory, "receipt", 0)) mutated = YES;
                        else if (errno != ENOENT) Fail(@"Unable to remove receipt file");
                    }
                } @finally { close(directory); }
            }
        } @finally { close(root); }
    }
}
static BOOL PreferenceDomainName(NSString *domain) {
    if (![domain isKindOfClass:NSString.class] || !domain.length || [domain isEqual:@"."] || [domain isEqual:@".."] || [domain containsString:@"/"]) return NO;
    NSData *utf8 = [domain dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    return utf8.length && !memchr(utf8.bytes, 0, utf8.length);
}
static BOOL PreferenceDomainAlias(NSString *domain) {
    return [@[@"kCFPreferencesAnyApplication", @"kCFPreferencesCurrentApplication", @"NSGlobalDomain", @".GlobalPreferences"] containsObject:domain];
}
static NSArray *PreferenceQueries(NSDictionary *target) {
    NSMutableArray *queries = [NSMutableArray new];
    for (NSString *identifier in target[@"identifiers"]) [queries addObject:@{@"domain":identifier, @"container":@""}];
    for (NSDictionary *container in target[@"containers"]) {
        NSMutableSet *domains = [NSMutableSet setWithObject:container[@"identifier"]];
        for (NSString *relative in @[@"Library/Preferences", @"Library/Preferences/ByHost"]) {
            NSString *directory = [container[@"path"] stringByAppendingPathComponent:relative];
            struct stat st;
            if (lstat(directory.fileSystemRepresentation, &st)) { Require(errno == ENOENT, @"Cannot inspect preference domains"); continue; }
            Require(S_ISDIR(st.st_mode) && !S_ISLNK(st.st_mode), @"Invalid preference directory");
            for (NSString *name in Children(directory)) {
                if (![name.pathExtension isEqual:@"plist"]) continue;
                NSString *domain = name.stringByDeletingPathExtension;
                if ([relative hasSuffix:@"ByHost"] && [[NSUUID alloc] initWithUUIDString:domain.pathExtension]) domain = domain.stringByDeletingPathExtension;
                Require(PreferenceDomainName(domain), @"Invalid application preference domain");
                // Reserved CF aliases remain physical container files, never logical CF scopes.
                if (!PreferenceDomainAlias(domain)) [domains addObject:domain];
            }
        }
        for (NSString *domain in domains) [queries addObject:@{@"domain":domain, @"container":container[@"path"]}];
    }
    return queries;
}
// Match preference domain discovery and verification to deletion locations.
// A container-only cleanup must not require global preferences to be empty,
// and external-only cleanup must neither scan nor clear container preferences.
static NSArray *CleanupPreferenceQueries(NSDictionary *target, NSArray *steps) {
    if ([steps containsObject:@"files"]) {
        NSArray *queries = PreferenceQueries(target);
        if ([steps containsObject:@"preferences"]) return queries;
        NSMutableArray *local = [NSMutableArray new];
        for (NSDictionary *query in queries) if ([query[@"container"] length]) [local addObject:query];
        return local;
    }
    NSMutableArray *external = [NSMutableArray new];
    if ([steps containsObject:@"preferences"])
        for (NSString *identifier in target[@"identifiers"]) [external addObject:@{@"domain":identifier, @"container":@""}];
    return external;
}
static NSArray *PreferenceQueriesForStep(NSArray *queries, NSString *step) {
    if (![step isEqual:@"files"] && ![step isEqual:@"preferences"]) return @[];
    NSMutableArray *selected = [NSMutableArray new];
    for (NSDictionary *query in queries) {
        BOOL local = [query[@"container"] length] > 0;
        if ((local && [step isEqual:@"files"]) || (!local && [step isEqual:@"preferences"])) [selected addObject:query];
    }
    return selected;
}
static void PreferenceCache(NSArray *queries, BOOL verify, BOOL refresh) {
    if (!queries.count) return;
    typedef void (*Flush)(CFStringRef, CFStringRef);
    typedef CFDictionaryRef (*Copy)(CFArrayRef, CFStringRef, CFStringRef, CFStringRef, CFStringRef);
    Flush flush = dlsym(RTLD_DEFAULT, "_CFPreferencesFlushCachesForIdentifier");
    Copy copy = dlsym(RTLD_DEFAULT, "_CFPreferencesCopyMultipleWithContainer");
    Require(flush && copy, @"Preference cache APIs unavailable");
    if (!verify && !refresh) return;
    NSMutableSet *flushed = [NSMutableSet new];
    for (NSDictionary *query in queries) {
        NSString *domain = query[@"domain"], *container = query[@"container"];
        if (refresh && ![flushed containsObject:domain]) {
            CFPreferencesSynchronize((__bridge CFStringRef)domain, CFSTR("mobile"), kCFPreferencesAnyHost);
            CFPreferencesSynchronize((__bridge CFStringRef)domain, CFSTR("mobile"), kCFPreferencesCurrentHost);
            flush((__bridge CFStringRef)domain, CFSTR("mobile")); [flushed addObject:domain];
        }
        if (!verify) continue;
        for (NSNumber *byHost in @[@NO, @YES]) {
            CFDictionaryRef values = copy(NULL, (__bridge CFStringRef)domain, CFSTR("mobile"), byHost.boolValue ? kCFPreferencesCurrentHost : kCFPreferencesAnyHost, container.length ? (__bridge CFStringRef)container : NULL);
            BOOL empty = !values || (CFGetTypeID(values) == CFDictionaryGetTypeID() && CFDictionaryGetCount(values) == 0);
            if (values) CFRelease(values);
            if (!empty) DataRemains(@"Application preferences remained in the system cache");
        }
    }
}
static double MonotonicSeconds(void);
#include "ProcessStop.inc"
#include "SafariWebsiteData.inc"
static NSMutableDictionary *KeychainQuery(NSString *group, id itemClass) {
    NSMutableDictionary *query = [@{(__bridge id)kSecClass:itemClass, (__bridge id)kSecAttrAccessGroup:group,
        (__bridge id)kSecAttrSynchronizable:(__bridge id)kSecAttrSynchronizableAny} mutableCopy];
    LAContext *context = [LAContext new]; context.interactionNotAllowed = YES;
    query[(__bridge id)kSecUseAuthenticationContext] = context;
    return query;
}
enum { KeychainItemsRemaining = 4 };
static int KeychainWork(NSArray *groups, BOOL clear, BOOL verifyEmpty) {
    NSArray *classes = @[(__bridge id)kSecClassIdentity, (__bridge id)kSecClassGenericPassword, (__bridge id)kSecClassInternetPassword, (__bridge id)kSecClassCertificate, (__bridge id)kSecClassKey];
    keychainStatus = errSecSuccess;
    keychainCount = 0;
    keychainClassCounts = [NSMutableDictionary new];
    if (!clear) for (NSString *itemClass in classes) keychainClassCounts[itemClass] = @0;
    if (clear) {
        for (NSString *group in groups) {
            for (id itemClass in classes) {
                keychainClass = itemClass; keychainPhase = @"delete";
                if (keychainParent && getppid() != keychainParent) return 5;
                keychainStatus = SecItemDelete((__bridge CFDictionaryRef)KeychainQuery(group, itemClass));
                if (keychainStatus != errSecSuccess && keychainStatus != errSecItemNotFound) return 2;
            }
        }
        return 0;
    }
    for (NSString *group in groups) {
        for (id itemClass in classes) {
            keychainClass = itemClass; keychainPhase = clear || verifyEmpty ? @"verify" : @"inspect";
            NSMutableDictionary *query = KeychainQuery(group, itemClass);
            query[(__bridge id)kSecReturnAttributes] = @YES; query[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitAll;
            CFTypeRef value = NULL; keychainStatus = SecItemCopyMatching((__bridge CFDictionaryRef)query, &value);
            keychainCount = 0; BOOL validType = YES;
            if (keychainStatus == errSecSuccess && !value) validType = NO;
            if (value) {
                CFTypeID type = CFGetTypeID(value);
                if (type == CFArrayGetTypeID()) keychainCount = (NSUInteger)CFArrayGetCount(value);
                else if (type == CFDictionaryGetTypeID()) keychainCount = 1;
                else validType = NO;
                CFRelease(value);
            }
            if (keychainStatus != errSecSuccess && keychainStatus != errSecItemNotFound) return 3;
            if (!validType) { keychainStatus = errSecDecode; return 3; }
            keychainClassCounts[itemClass] = @([keychainClassCounts[itemClass] unsignedIntegerValue] + keychainCount);
            if (verifyEmpty && keychainCount) return KeychainItemsRemaining;
        }
    }
    return 0;
}
static NSString *OwnExecutable(void) {
    uint32_t size = PATH_MAX; char path[PATH_MAX];
    Require(!_NSGetExecutablePath(path, &size), @"Cannot resolve cleanup worker executable");
    NSString *executable = Canonical([NSString stringWithUTF8String:path]);
    struct stat st; Require(!stat(executable.fileSystemRepresentation, &st) && S_ISREG(st.st_mode) && st.st_uid == 0 && !(st.st_mode & 022), @"Cleanup worker executable is not trusted");
    return executable;
}
static double MonotonicSeconds(void) {
    struct timespec value;
    Require(!clock_gettime(CLOCK_MONOTONIC, &value), @"Cannot read cleanup worker clock");
    return (double)value.tv_sec + (double)value.tv_nsec / 1000000000.0;
}
static void ReapWorker(pid_t child, int *status) {
    kill(child, SIGKILL);
    while (waitpid(child, status, 0) < 0 && errno == EINTR) {}
}
static NSDictionary *RunBoundedLimit(NSString *executable, NSArray<NSString *> *arguments, double timeout, NSUInteger maximum) {
    NSMutableArray *values = [NSMutableArray arrayWithObject:executable]; [values addObjectsFromArray:arguments];
    char **args = calloc(values.count + 1, sizeof(char *)); Require(args != NULL, @"Cannot allocate worker arguments");
    for (NSUInteger i = 0; i < values.count; i++) args[i] = (char *)[values[i] UTF8String];
    char *environment[] = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "HOME=/var/mobile", NULL};
    int descriptors[2]; Require(!pipe(descriptors), @"Cannot create keychain worker channel");
    posix_spawn_file_actions_t actions; posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, descriptors[1], STDOUT_FILENO);
    posix_spawn_file_actions_addclose(&actions, descriptors[0]); posix_spawn_file_actions_addclose(&actions, descriptors[1]);
    pid_t child; int spawned = posix_spawn(&child, executable.fileSystemRepresentation, &actions, NULL, (char *const *)args, environment);
    posix_spawn_file_actions_destroy(&actions); free(args); close(descriptors[1]);
    if (spawned) { close(descriptors[0]); Fail(@"Cannot start keychain worker"); }
    NSMutableData *output = [NSMutableData new]; int status = 0; BOOL reaped = NO;
    @try {
        int flags = fcntl(descriptors[0], F_GETFL);
        Require(flags >= 0 && !fcntl(descriptors[0], F_SETFL, flags | O_NONBLOCK), @"Cannot configure keychain worker channel");
        double deadline = MonotonicSeconds() + timeout;
        while (!reaped) {
            Require(MonotonicSeconds() < deadline, @"Keychain worker timed out and was stopped");
            struct pollfd channel = {.fd = descriptors[0], .events = POLLIN | POLLHUP};
            int ready = poll(&channel, 1, 100);
            Require(ready >= 0 || errno == EINTR, @"Keychain worker channel failed");
            Require(!(channel.revents & (POLLERR | POLLNVAL)), @"Keychain worker channel closed unexpectedly");
            if (ready > 0 && (channel.revents & (POLLIN | POLLHUP))) {
                char buffer[1024]; ssize_t length;
                while ((length = read(descriptors[0], buffer, sizeof(buffer))) > 0) {
                    Require(output.length + (NSUInteger)length <= maximum, @"Keychain worker response exceeded its limit");
                    [output appendBytes:buffer length:(NSUInteger)length];
                }
                Require(length >= 0 || errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR, @"Cannot read keychain worker response");
            }
            pid_t finished = waitpid(child, &status, WNOHANG);
            if (finished == child) reaped = YES;
            else Require(finished == 0 || errno == EINTR, @"Cannot wait for keychain worker");
        }
        char tail[1024]; ssize_t length;
        while ((length = read(descriptors[0], tail, sizeof(tail))) > 0) {
            Require(output.length + (NSUInteger)length <= maximum, @"Keychain worker response exceeded its limit");
            [output appendBytes:tail length:(NSUInteger)length];
        }
        Require(length >= 0 || errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR, @"Cannot finish keychain worker response");
    } @finally {
        close(descriptors[0]);
        if (!reaped) ReapWorker(child, &status);
    }
    return @{@"status":@(WIFEXITED(status) ? WEXITSTATUS(status) : -1), @"output":output};
}
static NSDictionary *RunBounded(NSString *executable, NSArray<NSString *> *arguments, double timeout) {
    return RunBoundedLimit(executable, arguments, timeout, 65536);
}
static void PrivateDirectory(NSString *directory) {
    struct stat st;
    Require([directory.stringByDeletingLastPathComponent isEqual:SessionRoot] && [directory.lastPathComponent hasPrefix:@".worker-"] &&
        [Canonical(directory) isEqual:directory] && !lstat(directory.fileSystemRepresentation, &st) && S_ISDIR(st.st_mode) && st.st_uid == 0 && (st.st_mode & 077) == 0, @"Unsafe keychain operation directory");
}
static NSDictionary *ExactEntitlements(NSDictionary *base, NSArray *groups) {
    Require([StringList(groups) isEqual:groups] && [NSSet setWithArray:groups].count == groups.count, @"Invalid exact keychain scope");
    NSMutableDictionary *entitlements = [base mutableCopy]; entitlements[@"keychain-access-groups"] = groups;
    return entitlements;
}
static NSArray *ValidatedKeychainScope(NSDictionary *target) {
    NSString *team = target[@"team"];
    Require(Identifier(team) && ![team containsString:@"."], @"Keychain signing team is unavailable");
    NSArray *prefixes = target[@"keychainPrefixes"] ?: @[team];
    Require([prefixes isKindOfClass:NSArray.class] && prefixes.count > 0 && [NSSet setWithArray:prefixes].count == prefixes.count, @"Invalid signed keychain prefixes");
    for (id prefix in prefixes) Require(Identifier(prefix) && ![prefix containsString:@"."], @"Invalid signed keychain prefix");
    NSArray *groups = StringList(target[@"keychainGroups"]);
    NSArray *appGroups = StringList(target[@"appGroups"]);
    for (NSString *group in groups) {
        NSString *lower = group.lowercaseString;
        BOOL teamGroup = NO;
        for (NSString *value in prefixes) {
            NSString *prefix = [value stringByAppendingString:@"."];
            if ([group hasPrefix:prefix] && group.length > prefix.length) { teamGroup = YES; break; }
        }
        BOOL appGroup = [appGroups containsObject:group];
        Require((teamGroup || appGroup) && ![lower hasPrefix:@"com.apple."] && ![lower hasPrefix:@"apple."] && ![lower isEqual:@"apple"] && ![lower hasPrefix:@"group.com.apple."] && ![lower hasPrefix:@"systemgroup."], @"Keychain group is outside the selected application's signing team");
    }
    return groups;
}
static void PreserveWorkerLoaderAnchor(NSString *parent, NSString *directory) {
    NSString *original = [parent.stringByDeletingLastPathComponent stringByAppendingPathComponent:@".jbroot"];
    struct stat link;
    if (lstat(original.fileSystemRepresentation, &link)) {
        Require(errno == ENOENT, @"Cannot inspect the installed worker loader anchor");
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE) || defined(SHADOW_ROOTHIDE)
        Fail(@"The installed worker loader anchor is unavailable");
#else
        return;
#endif
    }
    Require(S_ISLNK(link.st_mode) && link.st_uid == 0, @"The installed worker loader anchor is not trusted");
    NSString *destination = Canonical(original); struct stat root;
    Require(!lstat(destination.fileSystemRepresentation, &root) && S_ISDIR(root.st_mode) && root.st_uid == 0 && !(root.st_mode & 022), @"The installed worker loader destination is not trusted");
    NSString *relocated = [directory stringByAppendingPathComponent:@".jbroot"];
    Require(!symlink(destination.fileSystemRepresentation, relocated.fileSystemRepresentation) && [Canonical(relocated) isEqual:destination], @"Cannot preserve the private worker loader anchor");
}
// Preserve the reason and conflicting apps; never infer which app wrote an item.
static BOOL KeychainOwnershipComplete(NSDictionary *target) {
    if ([target[@"keychainGroups"] isKindOfClass:NSArray.class] && ![target[@"keychainGroups"] count]) return YES;
    return [(target[@"keychainOwnershipComplete"] ?: target[@"ownershipComplete"]) boolValue];
}
static void RequireKeychainOwnership(NSDictionary *target) {
    if (KeychainOwnershipComplete(target) && ![target[@"sharedKeychainGroups"] count]) return;
    failureDetails = @{@"kind":@"keychainOwnership", @"bundleID":target[@"bundleID"] ?: @"",
        @"keychainGroups":target[@"keychainGroups"] ?: @[],
        @"sharedKeychainGroups":target[@"sharedKeychainGroups"] ?: @[],
        @"sharedKeychainOwners":target[@"sharedKeychainOwners"] ?: @{},
        @"ownershipIssues":target[@"ownershipIssues"] ?: @[]};
    Fail([target[@"sharedKeychainGroups"] count] ? @"Keychain groups are shared with other apps." : @"Cannot check keychain permissions for some apps.");
}
static void RequireContainerOwnership(NSDictionary *target) {
    if (![target[@"preservedSharedGroups"] count]) return;
    failureDetails = @{@"kind":@"containerOwnership", @"bundleID":target[@"bundleID"] ?: @"",
        @"containerGroups":target[@"preservedSharedGroups"] ?: @[],
        @"sharedAppGroups":target[@"sharedAppGroups"] ?: @[],
        @"sharedGroupOwners":target[@"sharedGroupOwners"] ?: @{},
        @"ownershipIssues":target[@"groupOwnershipIssues"] ?: @[]};
    Fail([target[@"sharedAppGroups"] count] ? @"Application group containers are shared with other apps." : @"Cannot check app group permissions for some apps.");
}
@interface SHDWScopedWorker : NSObject
- (instancetype)initWithTarget:(NSDictionary *)target groups:(NSArray *)groups;
- (NSDictionary *)runForTarget:(NSDictionary *)target mode:(NSString *)mode request:(NSDictionary *)request;
- (void)close;
@end

@implementation SHDWScopedWorker {
    NSString *_directory;
    NSString *_parent;
    NSString *_worker;
    NSString *_identifier;
    NSString *_token;
    NSArray *_groups;
}

- (instancetype)initWithTarget:(NSDictionary *)target groups:(NSArray *)groups {
    if (!(self = [super init])) return nil;
    _parent = OwnExecutable();
    _identifier = [target[@"bundleID"] copy];
    _token = Hash(target);
    _groups = [groups copy];
    NSString *signer = Canonical([[_parent.stringByDeletingLastPathComponent stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"bin/ldid"]);
    struct stat st; Require(!stat(signer.fileSystemRepresentation, &st) && S_ISREG(st.st_mode) && st.st_uid == 0 && !(st.st_mode & 022), @"Keychain worker signer is not trusted");
    NSString *template = [SessionRoot stringByAppendingPathComponent:@".worker-XXXXXX"];
    char *temporary = strdup(template.fileSystemRepresentation); Require(temporary != NULL, @"Cannot allocate keychain operation directory");
    char *created = mkdtemp(temporary); _directory = created ? [NSString stringWithUTF8String:created] : nil; free(temporary);
    Require(_directory != nil, @"Cannot create keychain operation directory");
    @try {
        PrivateDirectory(_directory);
        _worker = [_directory stringByAppendingPathComponent:@"worker"];
        NSString *plist = [_directory stringByAppendingPathComponent:@"entitlements.plist"];
        Require([NSFileManager.defaultManager copyItemAtPath:_parent toPath:_worker error:NULL] && !chmod(_worker.fileSystemRepresentation, 0700), @"Cannot copy keychain worker");
        PreserveWorkerLoaderAnchor(_parent, _directory);
        NSDictionary *entitlements = ExactEntitlements(ExecutableEntitlements(_parent), groups);
        Require([entitlements writeToFile:plist atomically:YES] && !chmod(plist.fileSystemRepresentation, 0600), @"Cannot write exact keychain entitlements");
        NSDictionary *signedResult = RunBounded(signer, @[@"-Cadhoc", [@"-S" stringByAppendingString:plist], _worker], 30.0);
        Require([signedResult[@"status"] intValue] == 0 && [StringList(ExecutableEntitlements(_worker)[@"keychain-access-groups"]) isEqual:groups], @"Cannot sign or verify exact keychain worker scope");
        Require(!chmod(_worker.fileSystemRepresentation, 0700), @"Cannot secure signed keychain worker");
    } @catch (NSException *failure) {
        [self close];
        @throw failure;
    }
    return self;
}

- (NSDictionary *)runForTarget:(NSDictionary *)target mode:(NSString *)mode request:(NSDictionary *)request {
    RequireKeychainOwnership(target);
    Require(_directory && [_identifier isEqual:target[@"bundleID"]] && [_token isEqual:Hash(target)] &&
            [_groups isEqual:ValidatedKeychainScope(target)], @"Scoped worker application authority changed");
    PrivateDirectory(_directory);
    NSString *manifestPath = [_directory stringByAppendingPathComponent:@"manifest.plist"];
    NSString *requestPath = [_directory stringByAppendingPathComponent:@"request.plist"];
    // A read-only mode must never see a previous write's request.
    Require(!unlink(requestPath.fileSystemRepresentation) || errno == ENOENT, @"Cannot clear scoped worker request");
    @try {
        NSMutableDictionary *manifest = [@{@"parent":_parent, @"worker":_worker, @"token":_token, @"bundleID":_identifier, @"mode":mode, @"groups":_groups} mutableCopy];
        Require([manifest writeToFile:manifestPath atomically:YES] && !chmod(manifestPath.fileSystemRepresentation, 0600), @"Cannot secure keychain worker manifest");
        if (request) {
            NSData *data = StateRequestData(request);
            Require(data && data.length <= StateFrameLimit && [data writeToFile:requestPath options:NSDataWritingAtomic error:NULL] && !chmod(requestPath.fileSystemRepresentation, 0600), @"Cannot secure scoped worker request");
        }
        BOOL stateWorker = [mode hasPrefix:@"state-"];
        NSDictionary *execution = RunBoundedLimit(_worker, @[@"keychain-worker", _identifier, _token, mode], stateWorker ? 120.0 : 45.0, stateWorker ? StateEncodedOutputLimit : 65536);
        NSData *output = execution[@"output"]; NSDictionary *response = output.length ? [NSJSONSerialization JSONObjectWithData:output options:0 error:NULL] : nil;
        if ([mode isEqual:@"empty"] && [response[@"workerCode"] intValue] == KeychainItemsRemaining)
            DataRemains(@"Selected application data remained after cleanup");
        Require([execution[@"status"] intValue] == 0 && [response[@"ok"] boolValue], [NSString stringWithFormat:@"Keychain %@ failed (status %@, worker %@, class %@, phase %@, count %@)", mode, response[@"securityStatus"] ?: @"unavailable", response[@"workerCode"] ?: @"unavailable", response[@"itemClass"] ?: @"unavailable", response[@"phase"] ?: @"unavailable", response[@"itemCount"] ?: response[@"error"] ?: @"unavailable"]);
        return response;
    } @finally {
        if (unlink(requestPath.fileSystemRepresentation) && errno != ENOENT) [self close];
        if (unlink(manifestPath.fileSystemRepresentation) && errno != ENOENT) [self close];
    }
}

- (void)close {
    if (!_directory) return;
    [NSFileManager.defaultManager removeItemAtPath:_directory error:NULL];
    _directory = nil;
}
- (void)dealloc { [self close]; }
@end

#ifdef SHADOW_STATE_SUPPORT
static SHDWScopedWorker *PrepareScopedWorker(NSDictionary *target) {
    RequireKeychainOwnership(target);
    return [[SHDWScopedWorker alloc] initWithTarget:target groups:ValidatedKeychainScope(target)];
}
#endif

static NSDictionary *ScopedWorker(NSDictionary *target, NSString *mode, NSDictionary *request) {
    RequireKeychainOwnership(target);
    NSArray *groups = ValidatedKeychainScope(target);
    if (!groups.count && ![mode hasPrefix:@"state-"]) return @{@"ok":@YES, @"classCounts":@{}, @"countsQueried":@NO};
    SHDWScopedWorker *worker = [[SHDWScopedWorker alloc] initWithTarget:target groups:groups];
    @try { return [worker runForTarget:target mode:mode request:request]; }
    @finally { [worker close]; }
}
static NSDictionary *Keychain(NSDictionary *target, BOOL clear, BOOL verifyEmpty) {
    return ScopedWorker(target, clear ? @"clear" : verifyEmpty ? @"empty" : @"inspect", nil);
}
static int SessionLockForAccess(NSString *identifier, BOOL exclusive) {
    if (mkdir(SessionRoot.fileSystemRepresentation, 0700)) Require(errno == EEXIST, @"Cannot create cleanup session directory");
    struct stat st; Require(!lstat(SessionRoot.fileSystemRepresentation, &st) && S_ISDIR(st.st_mode) && st.st_uid == 0 && (st.st_mode & 077) == 0, @"Unsafe cleanup session directory");
    NSString *path = [SessionRoot stringByAppendingPathComponent:[Hash(@[identifier]) stringByAppendingString:@".lock"]];
    int fd = open(path.fileSystemRepresentation, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0 || fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_uid != 0 || st.st_nlink != 1) { if (fd >= 0) close(fd); Fail(@"Cannot open application operation session"); }
    if (flock(fd, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB)) { close(fd); stateFailureCode=@"busy"; Fail(@"An operation is already running."); }
    return fd;
}
static int SessionLock(NSString *identifier) { return SessionLockForAccess(identifier, YES); }
static NSString *SessionPath(NSString *identifier) { return [SessionRoot stringByAppendingPathComponent:[Hash(@[identifier]) stringByAppendingString:@".json"]]; }
static void SaveSession(NSString *identifier, NSDictionary *session) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:session options:0 error:NULL];
    Require([data writeToFile:SessionPath(identifier) options:NSDataWritingAtomic error:NULL], @"Cannot save cleanup progress");
    Require(!chmod(SessionPath(identifier).fileSystemRepresentation, 0600), @"Cannot secure cleanup progress");
}
// Use the same location-based scope for preparation, deletion and verification.
static NSUInteger CleanupLocations(NSDictionary *target, NSString *step, BOOL perform, NSDictionary *fileScope) {
    NSUInteger count = 0;
    if ([step isEqual:@"files"]) ContainerStep(fileScope ?: target, step, perform, &count);
    else if ([step isEqual:@"receipts"]) BundleReceipts(target, perform, &count);
    else ExternalStep(target, step, perform, &count);
    return count;
}

static NSUInteger CleanupRunStep(NSDictionary *target, NSString *step, NSArray *queries, NSDictionary *fileScope) {
    if ([step isEqual:@"keychain"]) {
        mutated = YES;
        Keychain(target, YES, NO);
        return 0;
    }
#ifdef SHADOW_STATE_SUPPORT
    if ([step isEqual:@"files"]) {
        // Capturing the baseline persists it before any container contents change.
        mutated = YES;
        ScopedWorker(target, @"state-fingerprint-reset-baseline", @{@"apply":@NO});
    }
#endif
    NSArray *domains = PreferenceQueriesForStep(queries, step);
    PreferenceCache(domains, NO, YES);
    NSUInteger count = CleanupLocations(target, step, YES, fileScope);
    PreferenceCache(domains, NO, YES);
    if ([step isEqual:@"web"]) count += ClearSafariWebsiteData();
#ifdef SHADOW_STATE_SUPPORT
    if ([step isEqual:@"files"])
        ScopedWorker(target, @"state-fingerprint-reset-baseline", @{@"apply":@YES});
#endif
    return count;
}

static void CleanupFinalize(NSDictionary *target, NSArray *steps) {
    if (![steps containsObject:@"files"]) return;
    Require(TargetStopped(target), @"Target application restarted during cleanup finalization");
    FinalizeSnapshots(target, steps);
}

static NSDictionary *CleanupVerify(NSDictionary *target, NSArray *steps, NSArray *queries, NSDictionary *fileScope) {
    NSMutableArray *residuals = [NSMutableArray new];
    __block NSException *firstError = nil;
    __block NSDictionary *firstDetails = nil;
    __block NSDictionary *keychainCounts = @{};
    VerifyCleanupSteps(target, steps, ^(NSString *step) {
        @try {
            if ([step isEqual:@"keychain"]) {
                keychainCounts = Keychain(target, NO, YES)[@"classCounts"];
                return;
            }
            NSUInteger count = CleanupLocations(target, step, NO, fileScope);
            if (count) DataRemains(@"Selected application data remained after cleanup");
            PreferenceCache(PreferenceQueriesForStep(queries, step), YES, NO);
        } @catch (NSException *exception) {
            if (!firstError) {
                firstError = exception;
                failureStep = step;
                firstDetails = failureDetails;
            }
            if ([exception.userInfo[@"errorCode"] isEqual:@"data_remaining"]) [residuals addObject:step];
        }
    });
    if (firstError) {
        remainingSteps = [residuals copy];
        failureDetails = firstDetails;
        @throw firstError;
    }
    return @{@"ok":@YES, @"recheckVerified":@YES,
             @"scope":@{@"steps":steps, @"preservedSharedGroups":target[@"preservedSharedGroups"],
                        @"systemSharedCachesCovered":@NO, @"keychainClassCounts":keychainCounts}};
}
#ifdef SHADOW_STATE_SUPPORT
#import "StateBackend.inc"
#endif
#import "SystemUpdates.inc"
static NSDictionary *Execute(int argc, const char *argv[]) {
    Require(argc >= 3, @"Expected inspect, prepare, or run and an application identifier");
    NSString *command = [NSString stringWithUTF8String:argv[1]], *identifier = [NSString stringWithUTF8String:argv[2]];
    Require(geteuid() == 0 && (getuid() == 0 || getuid() == 501), @"Cleanup requires the installed privileged helper");
    Require(!setgid(0) && !setuid(0) && getgid() == 0 && getegid() == 0 && getuid() == 0 && geteuid() == 0,
            @"Cannot enter the privileged filesystem context");
    if ([command isEqual:@"disable-updates"]) {
        Require(argc == 3, @"Unexpected update setting arguments.");
        return DisableUpdates(identifier);
    }
    if ([command isEqual:@"keychain-worker"]) {
        Require(argc == 5, @"Invalid private worker arguments");
        NSString *own = OwnExecutable();
        int (*pathForPID)(int, void *, uint32_t) = dlsym(RTLD_DEFAULT, "proc_pidpath");
        NSString *directory = own.stringByDeletingLastPathComponent; PrivateDirectory(directory);
        NSString *manifestPath = [directory stringByAppendingPathComponent:@"manifest.plist"];
        struct stat manifestStat; Require(!lstat(manifestPath.fileSystemRepresentation, &manifestStat) && S_ISREG(manifestStat.st_mode) && manifestStat.st_uid == 0 && (manifestStat.st_mode & 077) == 0 && manifestStat.st_nlink == 1, @"Unsafe keychain worker manifest");
        NSDictionary *manifest = ReadPlist(manifestPath);
        char parent[PATH_MAX] = {0};
        Require([manifest[@"worker"] isEqual:own] && [manifest[@"bundleID"] isEqual:identifier] && [manifest[@"token"] isEqual:[NSString stringWithUTF8String:argv[3]]] && [manifest[@"mode"] isEqual:[NSString stringWithUTF8String:argv[4]]] && pathForPID && pathForPID(getppid(), parent, sizeof(parent)) > 0 && [Canonical([NSString stringWithUTF8String:parent]) isEqual:manifest[@"parent"]], @"Keychain worker requires its trusted cleanup helper parent");
        struct stat parentStat; Require(!stat([manifest[@"parent"] fileSystemRepresentation], &parentStat) && S_ISREG(parentStat.st_mode) && parentStat.st_uid == 0 && !(parentStat.st_mode & 022), @"Untrusted cleanup helper parent");
        keychainParent = getppid();
        NSDictionary *scope = Resolve(identifier), *target = scope[@"target"];
        Require([scope[@"token"] isEqual:[NSString stringWithUTF8String:argv[3]]] && KeychainOwnershipComplete(target) && ![target[@"sharedKeychainGroups"] count], @"Keychain worker ownership changed");
        ValidatedKeychainScope(target);
        Require([manifest[@"groups"] isEqual:target[@"keychainGroups"]] && [StringList(ExecutableEntitlements(own)[@"keychain-access-groups"]) isEqual:target[@"keychainGroups"]], @"Keychain worker signed scope changed");
        NSString *mode = [NSString stringWithUTF8String:argv[4]];
#ifdef SHADOW_STATE_SUPPORT
        if ([mode hasPrefix:@"state-"]) return StateWorker(mode, target, directory);
#endif
        Require([@[@"inspect", @"clear", @"empty"] containsObject:mode], @"Invalid private worker mode");
        Require(!setgroups(0, NULL) && !setgid(501) && !setuid(501) && getuid() == 501 && geteuid() == 501, @"Cannot enter mobile keychain context");
        int code = KeychainWork(target[@"keychainGroups"], [mode isEqual:@"clear"], ![mode isEqual:@"inspect"]);
        return @{@"ok":@(code == 0), @"workerCode":@(code), @"securityStatus":@(keychainStatus), @"itemClass":keychainClass ?: @"", @"phase":keychainPhase ?: @"", @"itemCount":@(keychainCount),
            @"countsQueried":@(![mode isEqual:@"clear"]), @"classCounts":keychainClassCounts ?: @{},
            @"uid":@(getuid()), @"euid":@(geteuid()), @"gid":@(getgid()), @"egid":@(getegid())};
    }
#ifdef SHADOW_STATE_SUPPORT
    if ([command isEqual:@"state"]) return StateCommand(argc, argv);
#endif
    Require([@[@"inspect", @"prepare", @"run", @"finalize", @"recheck"] containsObject:command], @"Unknown cleanup operation");
    NSDictionary *scope = Resolve(identifier), *target = scope[@"target"];
    if ([command isEqual:@"inspect"]) {
        Require(argc == 3, @"Unexpected inspection arguments");
        return @{@"ok":@YES, @"token":scope[@"token"], @"target":target,
            @"capabilities":@{@"files":@YES, @"preferences":@YES, @"web":@YES, @"receipts":@YES,
                @"keychain":@(KeychainOwnershipComplete(target) && ![target[@"sharedKeychainGroups"] count])}};
    }
    if (argc != 5 || ![scope[@"token"] isEqual:[NSString stringWithUTF8String:argv[3]]])
        InvalidSession(@"Application identity changed; inspect it again");
    int lock = SessionLock(identifier);
    @try {
#ifdef SHADOW_STATE_SUPPORT
        NSString *pending = [[StateStorage stringByAppendingPathComponent:identifier] stringByAppendingPathComponent:@"pending.plist"];
        struct stat pendingInfo;
        Require(lstat(pending.fileSystemRepresentation, &pendingInfo) && errno == ENOENT,
                @"Finish the pending restoration before cleaning.");
#endif
        NSArray *order = @[@"files", @"preferences", @"web", @"keychain", @"receipts", @"fingerprint"];
        NSString *argument = [NSString stringWithUTF8String:argv[4]];
        if ([command isEqual:@"prepare"]) {
            NSArray *selected = [argument componentsSeparatedByString:@","]; NSMutableArray *steps = [NSMutableArray new];
            NSDictionary *keychainCounts = @{};
            for (NSString *step in order) if ([selected containsObject:step]) [steps addObject:step];
            Require(steps.count > 0 && steps.count == selected.count, @"Invalid or duplicate cleanup steps");
            NSDictionary *termination = Stop(target);
            for (NSString *step in steps) {
                if ([step isEqual:@"fingerprint"]) continue;
                failureStep = step;
                if ([step isEqual:@"keychain"]) { keychainCounts = Keychain(target, NO, NO)[@"classCounts"]; continue; }
                CleanupLocations(target, step, NO, nil);
            }
            // Capture custom domains before the container pass removes their files.
            NSArray *queries = @[];
            if ([steps containsObject:@"files"] || [steps containsObject:@"preferences"]) {
                failureStep = [steps containsObject:@"files"] ? @"files" : @"preferences";
                queries = CleanupPreferenceQueries(target, steps);
                PreferenceCache(queries, NO, NO);
            }
            failureStep = nil;
            SaveSession(identifier, @{@"containerScope":@"whole-v1", @"token":scope[@"token"], @"steps":steps, @"next":@0, @"created":@(NSDate.date.timeIntervalSince1970), @"preferenceQueries":queries});
            return @{@"ok":@YES, @"prepared":@YES, @"termination":termination, @"steps":steps, @"preservedSharedGroups":target[@"preservedSharedGroups"], @"keychainClassCounts":keychainCounts};
        }
        NSData *data = [NSData dataWithContentsOfFile:SessionPath(identifier)];
        NSDictionary *session = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        // Do not resume a pre-update session whose files step had partial scope.
        if (![session[@"containerScope"] isEqual:@"whole-v1"])
            InvalidSession(@"Cleanup scope changed; start a new cleanup operation");
        NSArray *steps = session[@"steps"]; NSUInteger next = [session[@"next"] unsignedIntegerValue];
        if ([command isEqual:@"finalize"] || [command isEqual:@"recheck"]) {
            ValidateCompletedSession(session, scope[@"token"], [argument componentsSeparatedByString:@","], order);
            if ([command isEqual:@"finalize"]) {
                CleanupFinalize(target, steps);
                return @{@"ok":@YES,@"finalized":@YES};
            }
            return CleanupVerify(target,steps,session[@"preferenceQueries"],nil);
        }
        Require([order containsObject:argument] && ![argument isEqual:@"fingerprint"], @"Invalid helper cleanup step");
        ValidateSession(session, scope[@"token"]);
        if (next >= steps.count || ![steps[next] isEqual:argument])
            InvalidSession(@"Cleanup session expired or step is out of order");
        Require(TargetStopped(target), @"Target application restarted; cleanup stopped");
        failureStep = argument;
        NSUInteger count = CleanupRunStep(target, argument, session[@"preferenceQueries"], nil);
        NSMutableDictionary *updated = [session mutableCopy]; updated[@"next"] = @(next + 1); SaveSession(identifier, updated);
        return @{@"ok":@YES, @"step":argument, @"removedEntries":@(count), @"mutated":@(mutated), @"executed":@YES, @"verified":@NO};
    } @finally { close(lock); }
}
int CleanerMain(int argc, const char *argv[]) {
    NSDictionary *result; int status = 0;
    @try { result = Execute(argc, argv); }
    @catch (NSException *exception) {
        BOOL recheck = argc >= 2 && !strcmp(argv[1], "recheck");
        NSNumber *partial = @(mutated || recheck);
        result = @{@"ok":@NO, @"error":exception.reason ?: @"Cleanup failed",
            @"partial":partial, @"stateMayBePartial":partial, @"outcomeUnknown":@NO,
            @"errorCode":exception.userInfo[@"errorCode"] ?: @"operation_failed",
            @"sourceDomain":exception.name, @"sourceCode":@1,
            @"details":failureDetails ?: @{}, @"remainingSteps":remainingSteps ?: @[],
            @"step":failureStep ?: (recheck ? @"recheck" : @"")};
        status = 1;
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:result options:NSJSONWritingSortedKeys error:NULL];
    if (data) { fwrite(data.bytes, 1, data.length, stdout); fputc('\n', stdout); }
    return status;
}
