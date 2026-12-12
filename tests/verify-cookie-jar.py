#!/usr/bin/env python3
"""Real CFNetwork cookie edits and interruption recovery."""
import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("fixtures", ROOT / "tests/verify-app-state.py")
fixtures = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixtures)
HARNESS = fixtures.HARNESS.split("static void ArchiveTests(", 1)[0] + r"""
#include <dlfcn.h>
@interface NSHTTPCookieStorage (CookieTest)
- (instancetype)_initWithCFHTTPCookieStorage:(CFTypeRef)handle;
- (void)_saveCookies:(dispatch_block_t)completion;
@end
int main(int argc, const char **argv) { @autoreleasepool {
    Check(argc == 2, @"fixture path");
    NSString *base = @(argv[1]), *live = [base stringByAppendingPathComponent:@"live"];
    NSString *root = [base stringByAppendingPathComponent:@"store"];
    NSString *cookieFile = [live stringByAppendingPathComponent:@"Library/Cookies/Cookies.binarycookies"];
    Mk(cookieFile.stringByDeletingLastPathComponent);
    CFTypeRef (*openStore)(CFAllocatorRef, CFURLRef, CFTypeRef) = dlsym(RTLD_DEFAULT,"CFHTTPCookieStorageCreateFromFile");
    Check(openStore != NULL, @"CFNetwork cookie file API");
    CFTypeRef handle = openStore(kCFAllocatorDefault, (__bridge CFURLRef)[NSURL fileURLWithPath:cookieFile], NULL);
    Check(handle != NULL, @"open synthetic cookie file");
    NSHTTPCookieStorage *cookies = [[NSHTTPCookieStorage alloc] _initWithCFHTTPCookieStorage:handle];
    CFRelease(handle);
    NSURL *url = [NSURL URLWithString:@"https://shadow-probe.invalid/path"];
    NSHTTPCookie *cookie = [NSHTTPCookie cookieWithProperties:@{NSHTTPCookieName:@"probe",
        NSHTTPCookieValue:@"before", NSHTTPCookieDomain:url.host, NSHTTPCookiePath:@"/",
        NSHTTPCookieExpires:[NSDate dateWithTimeIntervalSinceNow:86400]}];
    [cookies setCookie:cookie];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [cookies _saveCookies:^{dispatch_semaphore_signal(done);}];
    Check(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 8*NSEC_PER_SEC)), @"seed synthetic cookie");
    FakeBackend *backend = [FakeBackend new];
    backend.calls = [NSMutableArray new];
    backend.target = @{@"bundleID":BID, @"token":@"test-install", @"version":@"1", @"build":@"1",
        @"containers":@{@"data":live}, @"keychainGroups":@[]};
    backend.fingerprint = FP(A, @"saved", YES);
    backend.keychain = @[]; backend.preferences = @{};
    NSError *error = nil;
    SHDWAppStateStore *store = [[SHDWAppStateStore alloc] initWithRoot:root backend:backend error:&error];
    store.usesDirectoryBackups = YES;
    store.currentIdentityProvider = ^NSString *(NSString *bundle) { (void)bundle; return backend.fingerprint[@"data"][@"VendorIdentifier"]; };
    NSDictionary *saved = [store backupBundle:BID metadata:nil error:&error];
    Check(saved != nil, error.localizedDescription);
    NSString *relativeCookie = @"containers/data/Library/Cookies/Cookies.binarycookies";
    for (NSDictionary *entry in saved[@"archiveInfo"][@"entries"])
        Check(![entry[@"path"] isEqual:relativeCookie], @"Cookie files are omitted from new manifests");

    Check(![store cookiesBundle:BID idfv:A URL:url.absoluteString setCookies:nil error:&error] &&
        [error.userInfo[@"errorCode"] isEqual:@"active_environment"], @"active Jar rejected");
    backend.fingerprint = FP(B, @"live", YES);
    NSDictionary *read = [store cookiesBundle:BID idfv:A URL:url.absoluteString setCookies:nil error:&error];
    Check([read[@"cookieString"] isEqual:@"probe=before"], [NSString stringWithFormat:@"read saved Jar: %@",error]);
    Check(![store cookiesBundle:BID idfv:A URL:@"file:///tmp/other" setCookies:nil error:&error] &&
        [error.userInfo[@"errorCode"] isEqual:@"invalid_request"], @"only HTTP URLs are accepted");
    store.requester = @"rv";
    Check(![store cookiesBundle:BID idfv:A URL:url.absoluteString setCookies:nil error:&error] &&
        [error.userInfo[@"errorCode"] isEqual:@"ownership_conflict"], @"Jar obeys backup ownership");
    store.requester = @"phone";
    NSDictionary *before = StoreTree(root);
    Check(![store cookiesBundle:BID idfv:A URL:url.absoluteString setCookies:@[@"probe=bad; Domain=unrelated.invalid; Path=/"] error:&error], @"reject foreign cookie domain");
    Check([before isEqual:StoreTree(root)], @"rejected batch changed saved backup");
    // A prior manifest can retain stale Cookie sizes, dates and checksums.
    // These records must neither block Jar access nor survive its next write.
    NSString *manifestPath = [[[[root stringByAppendingPathComponent:BID] stringByAppendingPathComponent:@"snapshots"]
        stringByAppendingPathComponent:A] stringByAppendingPathComponent:@"manifest.plist"];
    NSMutableDictionary *oldManifest = [[NSDictionary dictionaryWithContentsOfFile:manifestPath] mutableCopy];
    NSMutableDictionary *oldInfo = [oldManifest[@"archiveInfo"] mutableCopy];
    NSMutableArray *oldEntries = [oldInfo[@"entries"] mutableCopy];
    struct stat cookieStat;
    Check(!lstat(cookieFile.fileSystemRepresentation, &cookieStat), @"inspect source fixture");
    [oldEntries addObject:@{@"path":relativeCookie, @"type":@"file", @"mode":@(cookieStat.st_mode & 07777),
        @"uid":@(cookieStat.st_uid), @"gid":@(cookieStat.st_gid), @"size":@(cookieStat.st_size + 123),
        @"mtime":@0, @"mtimeNsec":@0, @"birthtime":@0, @"birthtimeNsec":@0,
        @"sha256":[@"0" stringByPaddingToLength:64 withString:@"0" startingAtIndex:0]}];
    oldInfo[@"entries"] = oldEntries;
    oldInfo[@"logicalSize"] = @([oldInfo[@"logicalSize"] longLongValue] + cookieStat.st_size + 123);
    oldManifest[@"archiveInfo"] = oldInfo;
    Check([oldManifest writeToFile:manifestPath atomically:NO], @"install old manifest fixture");
    Check([store recheckBundle:BID idfv:A error:&error], @"old Cookie records do not trigger precision checks");
    __block BOOL interrupt = YES;
    store.progressHandler = ^(NSDictionary *event) {
        if (interrupt && [event[@"stage"] isEqual:@"manifest"]) {
            interrupt = NO;
            @throw [NSException exceptionWithName:@"Fixture" reason:@"interrupt cookie publication" userInfo:nil];
        }
    };
    Check(![store cookiesBundle:BID idfv:A URL:url.absoluteString
        setCookies:@[@"probe=after-longer; Path=/; Max-Age=86400; Secure; HttpOnly"] error:&error], @"interrupt between cookie and manifest");
    store.progressHandler = nil;
    read = [store cookiesBundle:BID idfv:A URL:url.absoluteString setCookies:nil error:&error];
    Check([read[@"cookieString"] isEqual:@"probe=after-longer"], [NSString stringWithFormat:@"resume cookie publication: %@",error]);
    Check([store recheckBundle:BID idfv:A error:&error], [NSString stringWithFormat:@"cookie backup metadata: %@",error]);
    NSDictionary *normalized = [NSDictionary dictionaryWithContentsOfFile:manifestPath];
    for (NSDictionary *entry in normalized[@"archiveInfo"][@"entries"])
        Check(![entry[@"path"] isEqual:relativeCookie], @"old Cookie record removed on first edit");
    NSData *manifestAfterMigration = [NSData dataWithContentsOfFile:manifestPath];
    Check(![Get(root,[BID stringByAppendingPathComponent:@"pending.plist"]) length], @"cookie journal finished");
    read = [store cookiesBundle:BID idfv:A URL:@"http://shadow-probe.invalid/path" setCookies:nil error:&error];
    Check([read[@"cookies"] count] == 0, @"secure cookies excluded from HTTP");
    Check([store cookiesBundle:BID idfv:A URL:url.absoluteString setCookies:@[@"probe=; Path=/; Max-Age=0"] error:&error] != nil,
        [NSString stringWithFormat:@"delete cookie: %@",error]);
    read = [store cookiesBundle:BID idfv:A URL:url.absoluteString setCookies:nil error:&error];
    Check([read[@"cookies"] count] == 0, @"expired cookie deleted");
    Check([store recheckBundle:BID idfv:A error:&error], [NSString stringWithFormat:@"empty Jar metadata: %@",error]);
    Check([[NSData dataWithContentsOfFile:manifestPath] isEqual:manifestAfterMigration], @"normal Cookie edits do not rewrite the manifest");
    Check([store cookiesBundle:BID idfv:A URL:url.absoluteString setCookies:@[@"probe=again; Path=/; Max-Age=86400"] error:&error] != nil,
        [NSString stringWithFormat:@"recreate Jar: %@",error]);
    Check([store recheckBundle:BID idfv:A error:&error], error.localizedDescription);
    Check(![store cookiesBundle:BID idfv:A URL:url.absoluteString setCookies:@[@"session=temporary; Path=/"] error:&error] &&
        [error.userInfo[@"errorCode"] isEqual:@"unsupported_operation"], @"session-only cookies cannot silently disappear");
    Check([store recheckBundle:BID idfv:A error:&error], error.localizedDescription);
    Check([store cookiesBundle:BID idfv:A URL:@"https://other.invalid/"
        setCookies:@[@"unrelated=kept; Path=/; Max-Age=86400"] error:&error] != nil, error.localizedDescription);
    Check([store cookiesBundle:BID idfv:A URL:url.absoluteString
        setCookies:@[@"__Host-check=domain=value; Secure; Path=/; Max-Age=86400"] error:&error] != nil,
        @"Domain text in a cookie value must not be interpreted as a Domain attribute");
    read = [store cookiesBundle:BID idfv:A URL:@"https://other.invalid/" setCookies:nil error:&error];
    Check([read[@"cookieString"] isEqual:@"unrelated=kept"], @"editing a URL preserves unrelated cookies");
    Check([store recheckBundle:BID idfv:A error:&error], error.localizedDescription);
    puts("cookie Jar: active rejection, saved read, domain rejection, interrupted metadata commit, Secure, delete and recreation passed");
} return 0; }
"""

with tempfile.TemporaryDirectory(prefix="shadow-cookie-test-") as directory:
    work = Path(directory)
    source = work / "main.m"
    source.write_text(HARNESS)
    prefix = fixtures.archive_prefix()
    command = ["xcrun", "--sdk", "macosx", "clang", "-fobjc-arc", "-fblocks", "-Wall", "-Wextra", "-Werror",
               "-Wno-deprecated-declarations", "-Wno-unused-function", "-framework", "Foundation", "-framework", "CFNetwork",
               "-I" + str(prefix / "include"), "-I" + str(ROOT / "src/AppState"), "-L" + str(prefix / "lib"), "-Wl,-rpath," + str(prefix / "lib"),
               str(source), *[str(ROOT / "src/AppState" / name) for name in
                             ("Archive.m", "State.m", "Index.m", "DirectoryExchange.c")],
               "-lsqlite3", "-larchive", "-lzstd", "-fsanitize=address,undefined", "-fno-omit-frame-pointer",
               "-o", str(work / "test")]
    zstd = os.environ.get("ZSTD_PREFIX") or next((p for p in ("/opt/homebrew/opt/zstd", "/usr/local/opt/zstd")
                                               if Path(p, "lib").is_dir()), None)
    if zstd:
        command += ["-L" + str(Path(zstd) / "lib"), "-Wl,-rpath," + str(Path(zstd) / "lib")]
    subprocess.run(command, check=True)
    subprocess.run([str(work / "test"), str(work / "fixture")], check=True,
                   env=dict(os.environ, ASAN_OPTIONS="detect_leaks=0:abort_on_error=1",
                            UBSAN_OPTIONS="halt_on_error=1:print_stacktrace=1"))
