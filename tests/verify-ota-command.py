"""Exercise the OTA command path against an isolated launchd double."""
from pathlib import Path
import subprocess
import tempfile
root = Path(__file__).resolve().parents[1]
policy = (root / "src/ShadowCleaner/SystemUpdates.inc").read_text()
fixture = r'''
#import <Foundation/Foundation.h>
#include <assert.h>
#include <unistd.h>
#include <grp.h>
#include <dlfcn.h>
static BOOL mutated, rejectCommand;
static NSUInteger calls;
static BOOL rootIdentity;
static int mockSetID(int value) { assert(value == 0); rootIdentity = YES; return 0; }
static int mockGetID(void) { return rootIdentity ? 0 : 501; }
#define setgid mockSetID
#define setuid mockSetID
#define getuid mockGetID
#define geteuid mockGetID
static NSString *plistPath;
static void Require(BOOL value, NSString *message) {
 if(!value) @throw [NSException exceptionWithName:@"fixture" reason:message userInfo:nil];
}
NSString *JBPath(NSString *path) { assert(rootIdentity);
 assert([path isEqual:@"/usr/bin/launchctl"]); return @"/fixture/rootless/usr/bin/launchctl"; }
static NSDictionary *RunBounded(NSString *path, NSArray *args, double timeout) {
 assert(rootIdentity);
 assert([path isEqual:@"/fixture/rootless/usr/bin/launchctl"]);
 assert(args.count == 2 && [args[0] isEqual:@"disable"] && [args[1] hasPrefix:@"system/com.apple."] && timeout == 8);
 calls++;
 if(rejectCommand) return @{@"status":@1};
 NSMutableDictionary *saved = [[NSDictionary dictionaryWithContentsOfFile:plistPath] mutableCopy];
 saved[[args[1] substringFromIndex:7]] = @YES;
 assert([saved writeToFile:plistPath atomically:YES]); return @{@"status":@0};
}
'''
main = r'''
@interface Reminder : NSObject <OTAFollowUpItem>
@property(copy) NSString *clientIdentifier;
@property(copy) NSString *uniqueIdentifier;
@end
@implementation Reminder
@end
@interface FollowUps : NSObject
@property(copy) NSArray *items;
@property NSUInteger clears;
@property BOOL keepItem;
@end
@implementation FollowUps
- (NSArray *)pendingFollowUpItems:(NSError **)error {
    if (!_items) *error = [NSError errorWithDomain:@"fixture" code:1 userInfo:nil];
    return _items;
}
- (BOOL)clearPendingFollowUpItemsWithUniqueIdentifiers:(NSArray *)ids error:(NSError **)error {
    assert([ids isEqual:@[OTAUpdateAvailable]]);
    _clears++;
    if (!_keepItem) self.items = [_items subarrayWithRange:NSMakeRange(1, _items.count - 1)];
    return YES;
}
@end
static void TestReminders(void) {
    FollowUps *service = [FollowUps new];
    id<OTAFollowUpController> controller = (id)service;
    assert(!ClearOTAUpdate(controller) && !service.clears);
    Reminder *update = [Reminder new], *setup = [Reminder new], *other = [Reminder new];
    update.clientIdentifier = other.clientIdentifier = OTAClient;
    update.uniqueIdentifier = OTAUpdateAvailable;
    other.uniqueIdentifier = @"other-update";
    setup.clientIdentifier = @"com.apple.purplebuddy";
    setup.uniqueIdentifier = @"com.apple.purplebuddy.revisitSkippedSteps";
    service.items = @[update, setup, other];
    service.keepItem = YES;
    assert(!ClearOTAUpdate(controller) && service.clears == 1);
    service.keepItem = NO;
    assert(ClearOTAUpdate(controller) && service.clears == 2);
    assert(([service.items isEqual:@[setup, other]]));
    setup.uniqueIdentifier = OTAUpdateAvailable;
    assert(ClearOTAUpdate(controller) && service.clears == 2);
    service.items = @[];
    assert(ClearOTAUpdate(controller) && service.clears == 2);
}

int main(int argc, const char **argv) { @autoreleasepool {
 TestReminders();
 assert(argc == 2); plistPath = @(argv[1]);
 assert([@{@"unrelated.service":@YES} writeToFile:plistPath atomically:YES]);
 assert([DisableUpdates(@"ota")[@"ok"] boolValue] && calls == 4 && mutated);
 NSDictionary *saved = [NSDictionary dictionaryWithContentsOfFile:plistPath];
 assert(saved.count == 5 && [saved[@"unrelated.service"] isEqual:@YES]);
 DisableUpdates(@"ota"); assert(calls == 8);
 rejectCommand = YES; BOOL failed = NO;
 @try { DisableUpdates(@"ota"); } @catch(NSException *e) { failed = YES; }
 assert(failed);
 puts("OTA: rootless launchctl, disable-only arguments, repeated apply, preserved services and failure propagation passed");
} }
'''
policy = policy.replace('@"/var/db/com.apple.xpc.launchd/disabled.plist"', 'plistPath')
with tempfile.TemporaryDirectory() as tmp:
 tmp = Path(tmp); source = tmp / "test.m"; binary = tmp / "test"
 source.write_text(fixture + policy + main)
 subprocess.run(["xcrun", "clang", "-fobjc-arc", "-Wall", "-Wextra", "-Werror", "-framework", "Foundation", str(source), "-o", str(binary)], check=True)
 subprocess.run([str(binary), str(tmp / "disabled.plist")], check=True)
