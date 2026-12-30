#!/usr/bin/env python3
"""Exercise Manager cleanup decisions with the real refresh callback and a write counter."""
from pathlib import Path
import os
import runpy
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
fixtures = runpy.run_path(str(ROOT / "tests/verify-backup-pagination.py"))
source = (ROOT / "src/Shadow.app/Screens/Cleanup/BackupPromptViewController.m").read_text()
prelude = fixtures["PRELUDE"].split("@interface Controller : NSObject")[0]
methods = "\n".join(fixtures["method"](source, signature) for signature in (
    "- (void)updateControls {", "- (void)refreshEnvironment {", "- (void)setActionLabel:", "- (void)backup {",
))
harness = prelude + r"""
@interface SHDWFingerprintStore : NSObject
+ (instancetype)sharedStore;
- (NSDictionary *)profileForBundleIdentifier:(NSString *)identifier;
@end
static BOOL hasSavedProfile;
@implementation SHDWFingerprintStore
+ (instancetype)sharedStore { return [self new]; }
- (NSDictionary *)profileForBundleIdentifier:(NSString *)identifier { (void)identifier; return hasSavedProfile ? @{@"saved":@YES} : nil; }
@end
@interface Prompt : NSObject
@property(strong) Service *service;
@property(strong) UIView *action, *actionTitle, *actionIcon, *direct, *message, *progressCard, *application;
@property(strong) NSError *operationError;
@property(copy) NSString *currentIDFV, *writtenID;
@property BOOL checkingEnvironment, blocked, retryCheck, canDiscard, working, finishing, cleanupCompleted;
- (void)refreshEnvironment;
- (void)backup;
@end
@implementation Prompt
- (void)close { self.finishing = YES; }
- (void)requestSheetLayout {}
- (void)startBackupAndClean {
    self.writtenID = self.currentIDFV;
    self.service.writes++;
}
""" + methods + r"""
@end
static NSString *const A = @"AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA";
static NSString *const B = @"BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB";
static NSDictionary *State(NSString *identifier) {
    return @{@"currentIDFV":identifier, @"currentSnapshot":@{}, @"restorePending":@NO};
}
static Prompt *NewPrompt(void) {
    Prompt *p = [Prompt new];
    for (NSString *key in @[@"action", @"actionTitle", @"actionIcon", @"direct", @"message", @"progressCard"])
        [p setValue:[UIView new] forKey:key];
    p.service = [Service new];
    [p refreshEnvironment];
    [p backup];
    assert(!p.service.writes && p.service.stateRequests == 1 && !p.service.requests);
    return p;
}
static Prompt *Start(void) {
    Prompt *p = NewPrompt();
    [p.service finishPage:State(A) error:nil];
    assert(p.action.enabled && p.direct.enabled);
    [p backup];
    assert(p.service.writes == 1 && [p.writtenID isEqual:A]);
    return p;
}
static NSError *Failure(NSDictionary *details) {
    NSMutableDictionary *info = [details mutableCopy];
    info[NSLocalizedDescriptionKey] = @"original failure";
    return [NSError errorWithDomain:@"local.fixture" code:1 userInfo:info];
}
int main(void) { @autoreleasepool {
    Prompt *empty = NewPrompt();
    [empty.service finishPage:State(@"") error:nil];
    assert(!empty.action.enabled && empty.direct.enabled && !empty.blocked);
    hasSavedProfile = YES;
    Prompt *missing = NewPrompt();
    [missing.service finishPage:State(@"") error:nil];
    assert(missing.action.enabled && !missing.direct.enabled && missing.blocked);
    assert([missing.message.text isEqual:@"The application has no valid fingerprint."]);
    [missing backup];
    assert(missing.finishing && !missing.service.writes);
    hasSavedProfile = NO;
    NSArray *cases = @[
        @[State(B), @{}],
        @[State(A), @{@"outcomeUnknown":@YES}],
        @[State(A), @{@"errorCode":@"outcome_unknown"}],
        @[State(A), @{@"stateMayBePartial":@YES}],
        @[State(A), @{@"backupIDFV":A}],
        @[@{@"currentIDFV":A, @"currentSnapshot":@{}, @"restorePending":@YES}, @{}],
        @[@{@"currentIDFV":A, @"currentSnapshot":@{@"owner":@"rv"}}, @{}],
        @[@{@"currentIDFV":A, @"currentSnapshot":@{@"unavailable":@YES}}, @{}]
    ];
    for (NSArray *item in cases) {
        Prompt *p = Start();
        p.operationError = Failure(item[1]);
        [p refreshEnvironment];
        [p.service finishPage:item[0] error:nil];
        assert(!p.message.hidden && [p.message.text containsString:@"original failure"] && !p.direct.enabled);
        assert([p.actionTitle.text isEqual:@"Close"] && [p.currentIDFV isEqual:A]);
        [p backup];
        assert(p.finishing && p.service.writes == 1);
    }
    Prompt *retry = Start();
    retry.operationError = Failure(@{});
    [retry refreshEnvironment];
    [retry.service finishPage:nil error:Failure(@{})];
    assert([retry.actionTitle.text isEqual:@"Check status"] && !retry.message.hidden && !retry.direct.enabled);
    [retry backup]; [retry backup];
    assert(retry.service.writes == 1 && retry.service.stateRequests == 3 && !retry.action.enabled);
    [retry.service finishPage:State(A) error:nil];
    assert([retry.actionTitle.text isEqual:@"Try again"] && !retry.direct.enabled);
    [retry backup];
    assert(retry.service.writes == 2 && [retry.writtenID isEqual:A]);

    Prompt *unknown = Start();
    unknown.operationError = Failure(@{@"outcomeUnknown":@YES});
    [unknown refreshEnvironment];
    [unknown.service finishPage:nil error:Failure(@{})];
    [unknown backup];
    [unknown.service finishPage:State(A) error:nil];
    [unknown backup];
    assert(unknown.finishing && unknown.service.writes == 1);
    puts("cleanup prompt: changed identity, pending state, unknown result, failed status check and explicit retry passed");
} return 0; }
"""
with tempfile.TemporaryDirectory(prefix="shadow-cleanup-prompt-") as directory:
    main = Path(directory) / "main.m"
    main.write_text(harness)
    binary = Path(directory) / "test"
    subprocess.run(["xcrun", "clang", "-fobjc-arc", "-fblocks", "-Wall", "-Wextra", "-Werror",
                    "-Wno-unused-function", "-fsanitize=address,undefined", "-framework", "Foundation",
                    "-framework", "CoreGraphics", "-I" + str(ROOT / "src/Shadow.app"),
                    "-I" + str(ROOT / "sdk/AppState"), str(main), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True, timeout=30,
                   env=dict(os.environ, ASAN_OPTIONS="detect_leaks=0:abort_on_error=1",
                            UBSAN_OPTIONS="halt_on_error=1"))
