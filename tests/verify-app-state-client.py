#!/usr/bin/env python3
"""Exercise the shared SDK against an isolated unprivileged process (no device data)."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
HELPER = r'''#!/usr/bin/python3
import base64, datetime, json, os, plistlib, stat, sys, time
if sys.argv[1] == "inspect":
    assert len(sys.argv) == 3 and not sys.stdin.buffer.read()
    os.write(1, b'{"ok":true,"token":"fixture"}')
    sys.exit(0)
if sys.argv[1] == "run":
    assert len(sys.argv) == 5 and sys.argv[3] == "fixture"
    if sys.argv[4] == "timeout":
        with open(__file__ + ".runs", "a") as calls:
            calls.write("run")
        time.sleep(10)
    if sys.argv[4] == "progress":
        print(json.dumps({"event":"progress","progress":{}}))
        print(json.dumps({"ok":True}))
        sys.exit(0)
    print(json.dumps({"ok":False,"step":"files","remainingSteps":["files"],"partial":True,
                      "error":"fixture failure","errorCode":"data_remaining","sourceDomain":"fixture",
                      "sourceCode":7,"posixCode":13,"details":{"kind":"fixture"}}))
    sys.exit(1)
assert len(sys.argv) == 5 and sys.argv[1] == "state"
assert sys.argv[2] == "local.fixture.app"
action = sys.argv[3]
if action in ("importState", "cookieGet", "cookieSet"):
    assert sys.argv[4] == "-"
    info = os.fstat(0)
    assert stat.S_ISREG(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600
    assert info.st_nlink == 0
    raw = sys.stdin.buffer.read()
    request = plistlib.loads(raw)
    if action == "importState":
        assert len(raw) > 8192
        assert request["state"] == b"\x00\xff\x01\x80" * 300000
else:
    assert sys.stdin.buffer.read() == b""
    request = plistlib.loads(base64.b64decode(sys.argv[4], validate=True))
with open(__file__ + ".calls", "a") as calls:
    calls.write(action + "\n")
mode_path = __file__ + ".mode"
mode = open(mode_path).read() if os.path.exists(mode_path) else request.get("mode", "valid")
def emit(value):
    sys.stdout.buffer.write(json.dumps(value, separators=(",", ":")).encode() + b"\n")
    sys.stdout.buffer.flush()
if mode.startswith("error:"):
    emit({"ok":False,"error":"本地化消息，与分类无关","errorCode":mode[6:],"sourceDomain":"fixture.source","sourceCode":41,"posixCode":13,"details":{"phase":"fixture"},"stateMayBePartial":True})
elif mode == "timeout":
    time.sleep(10)
elif mode == "malformed":
    os.write(1, b"{bad}\n")
elif mode == "partial":
    os.write(1, b'{"ok":true')
else:
    emit({"event":"progress", "progress":{"phase":"fixture"}})
    data = b"x" * (7 * 1024 * 1024) if mode == "large" else b"\x00\xff"
    result = {"data": data, "stdin": action == "importState"}
    if action == "importState":
        result["imported"] = True
    if action == "exportState":
        result.update(manifestSHA="a"*64, stateSHA="b"*64, dataSHA="c"*64)
    if action in ("externalClaim", "externalRelease", "externalOwnership"):
        result = {"idfv": request["idfv"], "owner": "rv" if action == "externalClaim" else "phone"}
    if action in ("backupAndReset", "discardAndReset"):
        result = dict(previous_idfv=request["idfv"], current_idfv="22222222-2222-4222-8222-222222222222", reset=True, verified=True)
        if action == "backupAndReset":
            result.update(idfv=request["idfv"], backup_id="snapshot:"+request["idfv"])
        else:
            result["backup_created"] = False
    if action == "externalBackupOverview":
        result = dict(format="ShadowBackupOverview1",bundle_id=sys.argv[2],backup_count=0,
                      phone_count=0,rv_count=0,total_size_bytes=0,latest_backup_at="")
    if action in ("cookieGet", "cookieSet"):
        result = {"cookies": [], "cookieString": "", "requester": request.get("requester", "phone")}
    if action == "editBusiness":
        assert request == {"idfv":"11111111-2222-3333-4444-555555555555", "business":{"businessStatus":"ordered", "businessNote":"Separate business note", "orderedAt":1796364000.5}}
        result = {"edited": True}
    if action == "externalEnvironmentState":
        assert request == {}
        result = dict(bundle_id=sys.argv[2], current_idfv="", current_snapshot={}, recovery_snapshot={}, restore_pending=False)
    if action == "externalQueryCatalog":
        if request.get("limit") == 1:
            assert request == {"offset":0,"limit":1,"expression":"owner = ? AND orderedAt < ?","args":["rv",200]}
        item = {"idfv":"11111111-2222-3333-4444-555555555555", "title":"saved", "note":"", "size":42}
        if request.get("search") == "badblob": item["Fingerprint_Data"] = b"unexpected"
        result = dict(bundle_id=sys.argv[2], current_idfv=item["idfv"], backups=[item], total=1, next_offset=1, has_more=False,
                      restore_pending=False, current_snapshot={}, recovery_snapshot={})
        if request.get("offset") == 100: result.update(backups=[], total=0, next_offset=100, has_more=False)
        if request.get("search") == "stalled": result.update(backups=[], next_offset=0, has_more=True)
        if request.get("search") == "offset": result["next_offset"] = 7
        if request.get("search") == "too-many": result.update(backups=[item]*101, total=101, next_offset=101)
        if request.get("search") == "bad-more": result["has_more"] = True
    if action == "externalBackupDetail":
        result = {"bundle_id":sys.argv[2], "backup":{"idfv":request["idfv"], "Fingerprint_Data":b"binary-plist"}}
    if action == "queryCatalog":
        assert request == {"search":"Été", "expression":"region = ?", "args":["FR"], "offset":2, "limit":2, "refresh":True}
        item = {"idfv":"11111111-2222-3333-4444-555555555555", "title":"Été", "note":"voyage", "date":datetime.datetime(2026,1,2), "size":4096, "owner":"phone", "status":"backed_up", "Fingerprint_Config":{"Localization":{"Region":"FR"}}}
        result = {"items":[item], "total":3, "nextOffset":3, "hasMore":0, "currentIDFV":item["idfv"], "currentSnapshot":item, "restorePending":0}
    if mode == "wrong-result":
        result = {"unrelated": True}
    if mode == "wrong-id":
        result = {"deleted": True, "idfv":"22222222-2222-4222-8222-222222222222"}
    if mode == "numeric":
        result = {"deleted": 1, "idfv":request["idfv"]}
    emit({"ok":True, "result":base64.b64encode(plistlib.dumps(result, fmt=plistlib.FMT_BINARY)).decode()})
'''
HARNESS = r'''
#import <Foundation/Foundation.h>
#import "SHDWAppStateClient.h"
#import "SHDWAppStateActions.h"
#import "SHDWHelperTransport.h"
#include <math.h>
static void Check(BOOL value, NSString *message) { if (!value) { fprintf(stderr,"SDK fixture failed: %s\n",message.UTF8String); exit(1); } }
@interface FixtureClient : SHDWAppStateClient @end
@implementation FixtureClient
- (BOOL)validateHelperAtPath:(NSString *)path error:(NSError **)error { (void)path; (void)error; return YES; }
@end
static NSUInteger Calls(NSString *path) {
    NSString *value=[NSString stringWithContentsOfFile:[path stringByAppendingString:@".calls"] encoding:NSUTF8StringEncoding error:NULL];
    return value.length ? [value componentsSeparatedByString:@"\n"].count-1 : 0;
}
static NSDictionary *Import(NSString *mode) {
    NSMutableData *state=[NSMutableData dataWithLength:1200000];
    unsigned char pattern[]={0,255,1,128};
    for (NSUInteger i=0;i<state.length;i++) ((unsigned char *)state.mutableBytes)[i]=pattern[i%4];
    return @{@"state":state,@"mode":mode};
}
int main(int argc,const char *argv[]) { @autoreleasepool {
    Check(argc==2,@"arguments"); NSString *path=@(argv[1]); NSError *error=nil;
    Check(!SHDWActionOptions(@"unknown") && (SHDWActionOptions(@"backup") & SHDWActionManager) &&
          !(SHDWActionOptions(@"discardAndReset") & SHDWActionManager), @"manager action scope changed");
    Check(SHDWStateBoolean(@YES) && SHDWStateBoolean(@NO) && !SHDWStateBoolean(@1) && !SHDWActionOptions(@"catalog"),
          @"obsolete catalog or numeric boolean accepted");
    SHDWHelperOptions cleanup = {.timeout=5, .frameLimit=1024*1024};
    NSDictionary *inspection=SHDWRunHelper(path,@[@"inspect",@"local.fixture.app"],nil,cleanup,nil,&error);
    Check([inspection[@"token"] isEqual:@"fixture"] && !error, @"single JSON cleanup reply");
    cleanup.mutating=YES;
    cleanup.partialOnInterruption=YES;
    Check(!SHDWRunHelper(path,@[@"run",@"local.fixture.app",@"fixture",@"files"],nil,cleanup,nil,&error) &&
          error.code==SHDWHelperRejected && [error.userInfo[@"step"] isEqual:@"files"] &&
          [error.userInfo[@"remainingSteps"] isEqual:@[@"files"]] && [error.userInfo[@"stateMayBePartial"] boolValue] &&
          [error.userInfo[@"errorCode"] isEqual:@"data_remaining"] && [error.userInfo[@"helperDetails"][@"kind"] isEqual:@"fixture"],
          @"cleanup failure lost step, partial state or details");
    NSError *source=error.userInfo[NSUnderlyingErrorKey];
    Check([source.domain isEqual:@"fixture"] && source.code==7 && [source.userInfo[NSUnderlyingErrorKey] code]==13,
          @"cleanup failure lost underlying cause");
    Check(!SHDWRunHelper(path,@[@"run",@"local.fixture.app",@"fixture",@"progress"],nil,cleanup,nil,&error) &&
          error.code==SHDWHelperInterrupted, @"unexpected progress accepted in cleanup reply");
    cleanup.timeout=1;
    Check(!SHDWRunHelper(path,@[@"run",@"local.fixture.app",@"fixture",@"timeout"],nil,cleanup,nil,&error) &&
          [error.userInfo[@"outcomeUnknown"] boolValue] && [error.userInfo[@"stateMayBePartial"] boolValue] &&
          [[NSString stringWithContentsOfFile:[path stringByAppendingString:@".runs"] encoding:NSUTF8StringEncoding error:NULL]
              isEqual:@"run"], @"interrupted cleanup replayed or lost uncertainty");
    FixtureClient *client=[[FixtureClient alloc]initWithHelperPath:path];
    client.timeout=10;
    __block NSUInteger progress=0; NSThread *caller=NSThread.currentThread;
    NSDictionary *value=[client invokeAction:@"importState" bundleIdentifier:@"local.fixture.app" request:Import(@"valid") progress:^(NSDictionary *event) {
        Check(NSThread.currentThread==caller && [event[@"phase"]isEqual:@"fixture"],@"progress calling thread"); progress++;
    } error:&error];
    Check(value && !error && [value[@"stdin"]boolValue] && progress==1,@"large binary stdin request");
    value=[client invokeAction:@"exportState" bundleIdentifier:@"local.fixture.app" request:@{@"mode":@"large"} progress:nil error:&error];
    Check(value && !error && [value[@"data"]length]==7*1024*1024,@"external response exceeds old frame limit");
    value=[client invokeAction:@"externalQueryCatalog" bundleIdentifier:@"local.fixture.app" request:@{@"offset":@0,@"limit":@1,@"expression":@"owner = ? AND orderedAt < ?",@"args":@[@"rv",@200]} progress:nil error:&error];
    Check(value && [value[@"total"]isEqual:@1] && !value[@"backups"][0][@"Fingerprint_Data"],@"external page must validate pagination and omit BLOBs");
    value=[client invokeAction:@"externalQueryCatalog" bundleIdentifier:@"local.fixture.app" request:@{@"offset":@100} progress:nil error:&error];
    Check(value && !error && [value[@"next_offset"] isEqual:@100] && ![value[@"backups"] count] &&
          ![value[@"has_more"] boolValue], @"empty continuation was rejected");
    for (NSString *scenario in @[@"badblob", @"stalled", @"offset", @"too-many", @"bad-more"])
        Check(![client invokeAction:@"externalQueryCatalog" bundleIdentifier:@"local.fixture.app"
                             request:@{@"search":scenario} progress:nil error:&error] && error.code == 6,
              @"external page accepted an invalid row, limit or continuation");
    Check(![client invokeAction:@"externalQueryCatalog" bundleIdentifier:@"local.fixture.app" request:@{@"refresh":@YES} progress:nil error:&error],@"external page accepted index rebuild option");
    value=[client invokeAction:@"externalBackupDetail" bundleIdentifier:@"local.fixture.app" request:@{@"idfv":@"11111111-2222-3333-4444-555555555555"} progress:nil error:&error];
    Check([value[@"backup"][@"Fingerprint_Data"]isKindOfClass:NSData.class],@"external detail must preserve binary fields over plist transport");
    for(NSString *action in @[@"externalClaim",@"externalRelease",@"externalOwnership",@"backupAndReset",@"discardAndReset",@"cookieGet",@"cookieSet"])
        Check([client invokeAction:action bundleIdentifier:@"local.fixture.app" request:@{@"idfv":@"11111111-2222-3333-4444-555555555555"} progress:nil error:&error]!=nil,@"ownership action rejected by shared SDK");
    for (NSString *action in @[@"backup", @"restore", @"externalDelete", @"backupAndReset", @"discardAndReset"]) {
        NSDictionary *bad=@{@"idfv":@"11111111-2222-3333-4444-555555555555", @"mode":@"wrong-result"};
        NSUInteger before=Calls(path);
        Check(![client invokeAction:action bundleIdentifier:@"local.fixture.app" request:bad progress:nil error:&error] &&
              error.code==6 && [error.userInfo[@"outcomeUnknown"] boolValue] && Calls(path)==before+1, @"invalid mutation result accepted or retried");
    }
    for (NSString *mode in @[@"numeric", @"wrong-id"]) {
        NSDictionary *bad=@{@"idfv":@"11111111-2222-3333-4444-555555555555", @"mode":mode};
        Check(![client invokeAction:@"externalDelete" bundleIdentifier:@"local.fixture.app" request:bad progress:nil error:&error] &&
              error.code==6, @"non-boolean or mismatched delete receipt accepted");
    }
    Check(![client invokeAction:@"externalBackupOverview" bundleIdentifier:@"local.fixture.app" request:@{@"mode":@"wrong-result"} progress:nil error:&error] &&
          error.code==6 && ![error.userInfo[@"outcomeUnknown"] boolValue], @"invalid overview treated as successful or mutating");
    NSUInteger stateCalls=Calls(path);
    value=[client invokeAction:@"externalEnvironmentState" bundleIdentifier:@"local.fixture.app" request:@{} progress:nil error:&error];
    Check(value && value[@"current_snapshot"] && !value[@"backups"] && !error, @"empty environment response rejected");
    Check(![client invokeAction:@"externalEnvironmentState" bundleIdentifier:@"local.fixture.app" request:@{@"limit":@1} progress:nil error:&error] &&
          error.code==2 && Calls(path)==stateCalls+1, @"metadata context query accepted paging parameters");
    NSUInteger overviewCalls=Calls(path);
    value=[client invokeAction:@"externalBackupOverview" bundleIdentifier:@"local.fixture.app" request:@{} progress:nil error:&error];
    Check(value && !error && Calls(path)==overviewCalls+1,@"backup overview rejected before helper dispatch");
    value=[client invokeAction:@"queryCatalog" bundleIdentifier:@"local.fixture.app" request:SHDWAppStateCatalogQuery(@"Été", @"region = ?", @[@"FR"], 2, 2, YES) progress:nil error:&error];
    Check(value && !error && [value[@"items"]count]==1 && [value[@"total"]isEqual:@3] && ![value[@"hasMore"]boolValue],@"paged query response lost");
    Check([value[@"items"][0][@"date"]isKindOfClass:NSDate.class] && [value[@"currentSnapshot"][@"Fingerprint_Config"][@"Localization"][@"Region"]isEqual:@"FR"],@"query metadata types/configuration lost");
    NSDictionary *businessRequest=@{@"idfv":@"11111111-2222-3333-4444-555555555555",@"business":@{@"businessStatus":@"ordered",@"businessNote":@"Separate business note",@"orderedAt":@1796364000.5}};
    Check([client invokeAction:@"editBusiness" bundleIdentifier:@"local.fixture.app" request:businessRequest progress:nil error:&error]!=nil,@"business edit rejected by SDK");
    NSUInteger calls=Calls(path);
    for (NSNumber *flag in @[@0,@1,@2]) {
        Check(![client invokeAction:@"restore" bundleIdentifier:@"local.fixture.app"
                            request:@{@"idfv":@"11111111-2222-3333-4444-555555555555", @"saveCurrent":flag}
                           progress:nil error:&error] && error.code==2 && Calls(path)==calls,
              @"numeric saveCurrent reached the helper");
    }
    for (NSString *action in @[@"unknown",@"catalog",@"externalCatalog",@"state;touch"]) {
        Check(![client invokeAction:action bundleIdentifier:@"local.fixture.app" request:@{} progress:nil error:&error] && error.code==2,@"unsupported action rejected");
    }
    for (NSString *bundle in @[@"",@"../local/app",@"local app",@"local\napp"]) {
        Check(![client invokeAction:@"externalQueryCatalog" bundleIdentifier:bundle request:@{} progress:nil error:&error] && error.code==2,@"bad bundle rejected");
    }
    for (NSNumber *timeout in @[@0,@(-1),@(NAN),@(INFINITY)]) {
        client.timeout=timeout.doubleValue;
        Check(![client invokeAction:@"externalQueryCatalog" bundleIdentifier:@"local.fixture.app" request:@{} progress:nil error:&error] && error.code==2,@"invalid timeout rejected");
    }
    client.timeout=10;
    Check(![client invokeAction:@"importState" bundleIdentifier:@"local.fixture.app" request:@{@"unsupported":[NSObject new]} progress:nil error:&error] && error.code==2,@"non-plist request rejected without exception");
    for (NSDictionary *query in @[@{@"refresh":@1}, @{@"limit":@0}, @{@"unknown":@YES}]) {
        Check(![client invokeAction:@"queryCatalog" bundleIdentifier:@"local.fixture.app" request:query progress:nil error:&error] && error.code==2, @"malformed catalog query rejected by shared validator");
    }
    for (NSDictionary *business in @[@{}, @{@"businessStatus":@"invalid",@"businessNote":@""}, @{@"businessStatus":@"ordered",@"businessNote":@"",@"orderedAt":@YES}, @{@"businessStatus":@"ordered",@"businessNote":@"",@"orderedAt":@(NAN)}, @{@"businessStatus":@"ordered",@"businessNote":@"",@"orderedAt":@0}, @{@"businessStatus":@"ordered",@"businessNote":@"",@"unknown":@1}]) {
        Check(![client invokeAction:@"editBusiness" bundleIdentifier:@"local.fixture.app" request:@{@"idfv":@"11111111-2222-3333-4444-555555555555",@"business":business} progress:nil error:&error] && error.code==2,@"malformed business edit reached helper");
    }
    for (NSDictionary *query in @[@{@"businessStatus":@"ordered"},@{@"expression":@"businessStatus = ?",@"args":@[@"invalid"]},@{@"expression":@"orderedAt >= ?",@"args":@[@YES]},@{@"expression":@"orderedAt < ?",@"args":@[@(INFINITY)]},@{@"expression":@"owner = ?"},@{@"args":@[]},@{@"sortBy":@"businessNote"}]) {
        Check(![client invokeAction:@"queryCatalog" bundleIdentifier:@"local.fixture.app" request:query progress:nil error:&error] && error.code==2,@"malformed business query reached helper");
    }
    Check(Calls(path)==calls,@"validation spawned no processes");
    SHDWAppStateClient *production=[[SHDWAppStateClient alloc]initWithHelperPath:path];
    Check(![production invokeAction:@"capabilities" bundleIdentifier:@"local.fixture.app" request:@{} progress:nil error:&error] && error.code==1 && Calls(path)==calls,@"untrusted helper rejected");
    for (NSString *mode in @[@"malformed",@"partial"]) {
        Check(![client invokeAction:@"exportState" bundleIdentifier:@"local.fixture.app" request:@{@"mode":mode} progress:nil error:&error] && error.code==4,@"malformed/partial frame rejected");
    }
    calls=Calls(path); client.timeout=0.3;
    NSTimeInterval start=NSProcessInfo.processInfo.systemUptime;

    for(NSString *code in @[@"busy",@"shadow_unavailable",@"invalid_request",@"restore_pending",@"active_environment",@"ownership_conflict",@"snapshot_unavailable",@"invalid_archive",@"permission_denied",@"operation_failed",@"outcome_unknown"]){
        Check(![client invokeAction:@"externalVerify" bundleIdentifier:@"local.fixture.app" request:@{@"mode":[@"error:" stringByAppendingString:code]} progress:nil error:&error],@"structured error returned success");
        Check([error.userInfo[@"outcomeUnknown"] boolValue] == [code isEqual:@"outcome_unknown"], @"machine code and unknown outcome diverged");
        NSError *source=error.userInfo[NSUnderlyingErrorKey],*posix=source.userInfo[NSUnderlyingErrorKey];
        Check([error.userInfo[@"errorCode"]isEqual:code]&&[source.domain isEqual:@"fixture.source"]&&source.code==41&&[posix.domain isEqual:NSPOSIXErrorDomain]&&posix.code==13&&[error.userInfo[@"helperDetails"][@"phase"]isEqual:@"fixture"]&&[error.userInfo[@"stateMayBePartial"]boolValue],@"stable structured helper error lost in SDK");
    }
    for (NSString *mode in @[@"malformed",@"partial",@"timeout"]) {
        Check([mode writeToFile:[path stringByAppendingString:@".mode"] atomically:YES encoding:NSUTF8StringEncoding error:NULL], @"fixture mode write");
        Check(![client invokeAction:@"queryCatalog" bundleIdentifier:@"local.fixture.app" request:SHDWAppStateCatalogQuery(@"Été", @"region = ?", @[@"FR"], 2, 2, YES) progress:nil error:&error] && error.code==4 && ![error.userInfo[@"outcomeUnknown"]boolValue] && ![error.userInfo[@"stateMayBePartial"]boolValue],@"read-only query interruption marked as mutation");
        Check([NSFileManager.defaultManager removeItemAtPath:[path stringByAppendingString:@".mode"] error:NULL], @"fixture mode cleanup");
    }
    calls=Calls(path);start=NSProcessInfo.processInfo.systemUptime;
    Check(![client invokeAction:@"importState" bundleIdentifier:@"local.fixture.app" request:Import(@"timeout") progress:nil error:&error] && error.code==4 && [error.userInfo[@"outcomeUnknown"]boolValue],@"import timeout preserves unknown outcome");
    Check(NSProcessInfo.processInfo.systemUptime-start<3 && Calls(path)==calls+1,@"timeout supervised with no automatic retry");
    Check([@"timeout" writeToFile:[path stringByAppendingString:@".mode"] atomically:YES encoding:NSUTF8StringEncoding error:NULL], @"business timeout fixture");
    calls=Calls(path);
    Check(![client invokeAction:@"editBusiness" bundleIdentifier:@"local.fixture.app" request:businessRequest progress:nil error:&error] && error.code==4 && [error.userInfo[@"outcomeUnknown"]boolValue] && ![error.userInfo[@"stateMayBePartial"]boolValue],@"business edit interruption lost unknown outcome or claimed live-state mutation");
    Check(Calls(path)==calls+1,@"business edit retried after lost response");
    Check([NSFileManager.defaultManager removeItemAtPath:[path stringByAppendingString:@".mode"] error:NULL], @"business timeout fixture cleanup");
    SHDWAppStateCookieJar *jar = [client cookieJarForBundleIdentifier:@"local.fixture.app" idfv:@"11111111-2222-3333-4444-555555555555"];
    jar.requester = @"rv";
    NSURL *cookieURL = [NSURL URLWithString:@"https://example.invalid/"];
    Check([[jar getCookieString:cookieURL error:&error] isEqual:@""], @"bound CookieJar read");
    Check([jar setCookies:@[@"a=b; Max-Age=100"] URL:cookieURL error:&error], @"bound CookieJar write");
    Check([@"timeout" writeToFile:[path stringByAppendingString:@".mode"] atomically:YES encoding:NSUTF8StringEncoding error:NULL], @"cookie timeout fixture");
    calls = Calls(path);
    Check(![jar setCookie:@"a=b; Max-Age=100" URL:cookieURL error:&error] &&
        [error.userInfo[@"outcomeUnknown"] boolValue] && Calls(path) == calls + 1, @"CookieJar timeout remains unknown without replay");
    Check([NSFileManager.defaultManager removeItemAtPath:[path stringByAppendingString:@".mode"] error:NULL], @"cookie timeout fixture cleanup");
    puts("shared AppState SDK: bounded stdin, private unlinked input, >8MiB response, validation, caller-thread progress, malformed frames and timeout/no-retry passed");
} return 0; }
'''

def main():
    if sys.platform != "darwin":
        raise SystemExit("This optional check requires macOS Foundation")
    with tempfile.TemporaryDirectory(prefix="shadow-app-state-client-") as directory:
        temp=Path(directory).resolve()
        helper=temp/"helper"
        helper.write_text(HELPER)
        helper.chmod(0o700)
        harness=temp/"main.m"
        harness.write_text(HARNESS)
        binary=temp/"check"
        subprocess.run(["xcrun","clang","-fobjc-arc","-fblocks","-Wall","-Wextra","-Werror","-framework","Foundation","-fsanitize=address,undefined","-fno-omit-frame-pointer","-g","-O1","-I"+str(ROOT/"sdk/AppState"),str(harness),str(ROOT/"sdk/AppState/SHDWAppStateClient.m"),"-o",str(binary)],check=True)
        env=dict(os.environ,ASAN_OPTIONS="detect_leaks=0:abort_on_error=1",UBSAN_OPTIONS="halt_on_error=1:print_stacktrace=1")
        subprocess.run([str(binary),str(helper)],env=env,check=True,timeout=40)

if __name__ == "__main__":
    main()
