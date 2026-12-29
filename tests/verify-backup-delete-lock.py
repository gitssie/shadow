#!/usr/bin/env python3
"""Run business-status deletion rules and legacy field compatibility against the store."""
import importlib.util
from pathlib import Path

spec = importlib.util.spec_from_file_location("app_state", Path(__file__).with_name("verify-app-state.py"))
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)
CASES = r'''
static void DeleteLockTests(NSString *base) {
    NSString *root=[base stringByAppendingPathComponent:@"store"], *data=[base stringByAppendingPathComponent:@"live"];
    Mk(data);Put(data,@"payload",Bytes(@"unchanged"));
    FakeBackend *backend=TimingBackend(data);NSError *error=nil;
    SHDWAppStateStore *store=[[SHDWAppStateStore alloc]initWithRoot:root backend:backend error:&error];
    Check(store&&[store backupBundle:BID metadata:nil error:&error],@"initial backup");
    NSString *path=SnapshotPath(root,A,@"manifest.plist");
    NSString *d=Digest(SnapshotPath(root,A,@"data.tar.zst")),*s=Digest(SnapshotPath(root,A,@"state.tar.zst"));
    Check(![store deleteBundle:BID idfv:A error:&error]&&[error.userInfo[@"errorCode"]isEqual:@"backup_not_dead"],@"legacy unset business status allowed deletion");
    for (NSNumber *legacyLock in @[@NO,@YES]) {
        Check([store setDeleteLockedBundle:BID idfv:A locked:legacyLock.boolValue error:&error],@"retain legacy field API");
        for (NSString *status in @[@"unset",@"listing",@"listed",@"ordered",@"printed",@"shipped",@"awaiting_inspection",@"withdrawing",@"completed",@"item_verification"]) {
            Check([store editBusinessBundle:BID idfv:A business:@{@"businessStatus":status,@"businessNote":@""} error:&error],@"set non-deletable business status");
            NSData *manifest=[NSData dataWithContentsOfFile:path];
            Check(![store deleteBundle:BID idfv:A error:&error]&&[error.userInfo[@"errorCode"]isEqual:@"backup_not_dead"],@"non-dead backup deleted");
            Check([manifest isEqual:[NSData dataWithContentsOfFile:path]]&&[d isEqual:Digest(SnapshotPath(root,A,@"data.tar.zst"))]&&[s isEqual:Digest(SnapshotPath(root,A,@"state.tar.zst"))],@"rejected deletion changed backup files");
        }
    }
    Check([store editBusinessBundle:BID idfv:A business:@{@"businessStatus":@"dead",@"businessNote":@""} error:&error],@"mark dead");
    backend.fingerprint=FP(B,@"other",YES);
    Check([store claimBundle:BID idfv:A error:&error]!=nil,@"claim backup");
    Check(![store deleteBundle:BID idfv:A error:&error]&&[error.userInfo[@"errorCode"]isEqual:@"ownership_conflict"],@"dead status bypassed ownership");
    store.requester=@"rv";
    Check([store editBusinessBundle:BID idfv:A business:@{@"businessStatus":@"ordered",@"businessNote":@""} error:&error],@"change status after details were read");
    Check(![store deleteBundle:BID idfv:A error:&error]&&[error.userInfo[@"errorCode"]isEqual:@"backup_not_dead"],@"external deletion trusted stale dead status");
    Check([store releaseBundle:BID idfv:A error:&error]!=nil,@"release backup");store.requester=nil;
    Check([store editBusinessBundle:BID idfv:A business:@{@"businessStatus":@"dead",@"businessNote":@""} error:&error],@"mark dead again");
    Check([[NSDictionary dictionaryWithContentsOfFile:path][@"deleteLocked"]boolValue],@"legacy field was discarded");
    Check([store deleteBundle:BID idfv:A error:&error],@"dead backup with legacy lock could not be deleted");
    Check(![NSFileManager.defaultManager fileExistsAtPath:path],@"deleted backup remained published");
    puts("backup deletion: only dead business status, ignored legacy lock, current database state, ownership and immutable rejected sources passed");
}

'''
start = fixture.HARNESS.index("int main(int argc,const char *argv[])")
fixture.HARNESS = "#pragma clang diagnostic ignored \"-Wunused-function\"\n" + fixture.HARNESS[:start] + CASES + r'''
int main(int argc,const char *argv[]){@autoreleasepool{Check(argc==3,@"arguments");NSString *base=@(argv[1]);Mk(base);DeleteLockTests(base);return 0;}}
'''
if __name__ == "__main__":
    fixture.main()
