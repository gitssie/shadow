#!/usr/bin/env python3
"""Exercise Safari website-data cleanup with real filesystem and mocked Safari lookup and signals."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "src/ShadowCleaner/SafariWebsiteData.inc"
HARNESS = r'''
#import <Foundation/Foundation.h>
#include <signal.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <stdint.h>
#include <dirent.h>
#include <string.h>
static BOOL mutated;
static NSString *DataRoot;
static NSDictionary *application, *registered;
static NSUInteger lookups, signals;
static pid_t currentPID, currentViewPID;
static NSUInteger viewSignals;
static int signalError;
static void Fail(NSString *message) { @throw [NSException exceptionWithName:@"FixtureFailure" reason:message userInfo:nil]; }
static void Require(BOOL condition, NSString *message) { if (!condition) Fail(message); }
static NSString *Canonical(NSString *path) {
    char value[PATH_MAX]; Require(realpath(path.fileSystemRepresentation,value)!=NULL,@"canonical fixture path");
    return @(value);
}
static id RegisteredProxy(NSString *identifier, BOOL extension) {
    Require([identifier isEqual:@"com.apple.mobilesafari"]&&!extension,@"wrong registration lookup");return application;
}
static NSDictionary *Container(NSString *path) {
    struct stat st;Require(!lstat(path.fileSystemRepresentation,&st),@"fixture container stat");
    return @{@"path":path,@"inode":@(st.st_ino),@"device":@(st.st_dev),@"identifier":@"com.apple.mobilesafari"};
}
static NSDictionary *RegisteredContainer(NSURL *url, NSString *root, NSString *identifier) {
    Require([root isEqual:DataRoot]&&[identifier isEqual:@"com.apple.mobilesafari"]&&[url.path.stringByDeletingLastPathComponent isEqual:root],@"wrong registered data container");
    return registered ?: Container(url.path);
}
static pid_t ApplicationProcessID(NSString *identifier) {
    if ([identifier isEqual:@"com.apple.SafariViewService"]) return currentViewPID;
    Require([identifier isEqual:@"com.apple.mobilesafari"], @"wrong process lookup");
    lookups++;
    return currentPID;
}
static int FakeKill(pid_t pid, int signal) {
    if (pid == 346 && signal == SIGKILL) { viewSignals++; return 0; }
    Require(pid == 345 && signal == SIGKILL, @"unexpected process or signal");
    signals++;
    errno = signalError;
    return signalError ? -1 : 0;
}
__REMOVE_AT__
__OPEN_CONTAINER__
static BOOL simulateFailure;
static BOOL RemoveFixture(int parent, const char *name) {
    if (simulateFailure && !strcmp(name, "Cookies")) return NO;
    return RemoveAt(parent, name);
}
#define RemoveAt RemoveFixture
#define kill FakeKill
#include "__SOURCE__"
#undef kill
static void Reset(void) {
    mutated = NO;
    signals = lookups = currentPID = currentViewPID = viewSignals = signalError = 0;
    registered = nil;
}
static void Put(NSString *root, NSString *relative) {
    NSString *path=[root stringByAppendingPathComponent:relative];
    Require([NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL],@"create fixture parent");
    Require([@"fixture" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL],@"write fixture");
}
static BOOL Exists(NSString *root, NSString *relative) { return [NSFileManager.defaultManager fileExistsAtPath:[root stringByAppendingPathComponent:relative]]; }
static NSString *NewContainer(NSString *name) {
    NSString *path=[DataRoot stringByAppendingPathComponent:name];
    Require([NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:NULL],@"create container");
    return path;
}
static void UseContainer(NSString *path) {
    application = @{@"dataContainerURL":[NSURL fileURLWithPath:path]};
    Reset();
}
static NSString *const Cookie=@"Library/Cookies/Cookies.binarycookies";
int main(int argc,const char *argv[]) { @autoreleasepool {
    Require(argc==2,@"expected fixture root");DataRoot=Canonical(@(argv[1]));
    NSString *absent=NewContainer(@"missing-data");UseContainer(absent);Reset();currentPID=345;
    NSUInteger count = ClearSafariWebsiteData();
    Require(!count&&!lookups&&!signals&&!mutated,@"missing website data must skip process work");
    NSString *path=NewContainer(@"dynamic-container");UseContainer(path);
    NSString *outside=NewContainer(@"unrelated-app");Put(outside,@"preserved");
    NSArray *scopes=@[@"Library/Cookies",@"Library/WebKit",@"Library/Caches",@"Library/HTTPStorages"];
    NSArray *preserved=@[@"Library/Safari/history",@"Library/Preferences/settings.plist",@"Documents/preserved",@"Library/Other/preserved"];
    for(NSString *scope in scopes)Put(path,[scope stringByAppendingPathComponent:@"fixture"]);
    Put(path,Cookie);Put(path,@"Library/WebKit/WebsiteData/LocalStorage/origin.localstorage");Put(path,@"Library/Caches/WebKit/NetworkCache/entry");
    Require(!symlink([[outside stringByAppendingPathComponent:@"preserved"] fileSystemRepresentation],[[path stringByAppendingPathComponent:@"Library/Cookies/linked-cookie"] fileSystemRepresentation]),@"create nested data symlink");
    for(NSString *item in preserved)Put(path,item);
    Reset();count = ClearSafariWebsiteData();
    Require(count==4&&lookups==1&&!signals&&mutated,@"absent Safari did not take immediate website-data path");
    for(NSString *scope in scopes)Require(!Exists(path,scope),@"website data scope survived");
    for(NSString *item in preserved)Require(Exists(path,item),@"unrelated Safari data removed");
    Require(Exists(outside,@"preserved"),@"nested symlink followed outside Safari");
    for(NSString *scope in scopes)Put(path,[scope stringByAppendingPathComponent:@"fixture"]);
    Reset();currentPID=345;count = ClearSafariWebsiteData();
    Require(signals == 1 && lookups == 1 && count == 4, @"expected one stop across all scopes");
    for (NSString *scope in scopes) Require(!Exists(path,scope), @"active Safari data scope survived");

    Put(path, Cookie);
    Reset();
    currentPID = 345;
    signalError = ESRCH;
    ClearSafariWebsiteData();
    Require(signals == 1 && !Exists(path,Cookie), @"Safari exited before kill");
    Put(path, Cookie);
    Reset();
    currentPID = 345;
    signalError = EPERM;
    Require(ClearSafariWebsiteData() == 1 && signals == 1 && !Exists(path,Cookie), @"signal error blocked cleanup");
    Put(path, Cookie); Reset(); currentViewPID=346;
    Require(ClearSafariWebsiteData()==1 && viewSignals==1 && !Exists(path,Cookie), @"SafariViewService was not stopped during cookie cleanup");
    NSString *other=NewContainer(@"outside");Put(other,@"Cookies/fixture");
    NSString *libAlias=NewContainer(@"library-symlink");Require(!symlink(other.fileSystemRepresentation,[[libAlias stringByAppendingPathComponent:@"Library"] fileSystemRepresentation]),@"create Library symlink");
    UseContainer(libAlias); Require(!ClearSafariWebsiteData(), @"unsafe container should be skipped");
    Require(Exists(other,@"Cookies/fixture")&&!mutated,@"Library symlink escaped scope");
    for(NSString *scope in scopes){
        NSString *alias=NewContainer([@"root-symlink-" stringByAppendingString:scope.lastPathComponent]);Put(alias,@"Library/preserved");
        Require(!symlink([[other stringByAppendingPathComponent:@"Cookies"] fileSystemRepresentation],[[alias stringByAppendingPathComponent:scope] fileSystemRepresentation]),@"create data-root symlink");
        UseContainer(alias);
        ClearSafariWebsiteData();
        Require(Exists(other,@"Cookies/fixture")&&!mutated,@"website-data root symlink escaped scope");
    }
    NSString *mixed = NewContainer(@"mixed");
    Put(mixed, @"Library/Cookies");
    Put(mixed, @"Library/Caches/entry");
    UseContainer(mixed);
    count = ClearSafariWebsiteData();
    Require(count == 1 && Exists(mixed, @"Library/Cookies") && !Exists(mixed, @"Library/Caches"), @"unexpected file blocked later cleanup");
    UseContainer(path);
    Put(path, Cookie);
    Put(path, @"Library/Caches/after");
    simulateFailure = YES;
    Require(ClearSafariWebsiteData() == 1, @"incorrect partial removal count");
    simulateFailure = NO;
    Require(Exists(path, Cookie) && !Exists(path, @"Library/Caches"), @"failure skipped later directory");
    NSDictionary *before=Container(path);NSString *moved=[path stringByAppendingString:@"-old"];
    Require(!rename(path.fileSystemRepresentation,moved.fileSystemRepresentation),@"move container");NewContainer(@"dynamic-container");Put(path,Cookie);
    UseContainer(path); registered = before; Require(!ClearSafariWebsiteData(), @"unsafe container should be skipped");
    Require(Exists(path,Cookie)&&!mutated,@"replaced container identity accepted");
    puts("Safari website data: dynamic registration, absent-process fast path, Cookie/WebKit/Cache/HTTP scopes, unrelated data preservation, single stop, concurrent exit, symlink/inode guards and partial failures passed");
}return 0;}
'''

with tempfile.TemporaryDirectory(prefix="shadow-safari-website-data-") as directory:
    temp = Path(directory)
    source = temp / "main.m"
    cleaner = (ROOT / "src/ShadowCleaner/Cleaner.m").read_text()
    begin = cleaner.index("static BOOL RemoveAt(")
    end = cleaner.index("// Container data is one location-based scope", begin)
    opening = cleaner[cleaner.index("static int OpenCleanupContainer("):cleaner.index("static void ContainerStep(")]
    source.write_text(HARNESS.replace("__OPEN_CONTAINER__", opening).replace("__SOURCE__", str(SOURCE)).replace("__REMOVE_AT__", cleaner[begin:end]))
    binary = temp / "check"
    subprocess.run([
        "xcrun", "--sdk", "macosx", "clang", "-fobjc-arc", "-fblocks",
        "-Wall", "-Wextra", "-Werror", "-framework", "Foundation",
        str(source), "-o", str(binary),
    ], check=True)
    fixture = temp / "containers"
    fixture.mkdir()
    subprocess.run([str(binary), str(fixture)], check=True)
