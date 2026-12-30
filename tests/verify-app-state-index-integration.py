#!/usr/bin/env python3
"""Exercise the production backup store and SQLite index with real archives."""
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
ROOT = Path(__file__).resolve().parents[1]
fixtures = runpy.run_path(str(ROOT / "tests/verify-app-state.py"))
harness = fixtures["HARNESS"].replace("int main(", "int OriginalFixtureMain(")
harness += r'''
#import "Index.h"
#import "BackupStatus.h"
static NSUInteger payloadReads, pageReads;
static IMP originalQuery, originalSummary;
static NSUInteger summaryReads;
static NSDictionary *ObservedSummary(id index, SEL selector, NSString *bundle, NSString *identifier, NSError **error) {
    summaryReads++;
    return ((NSDictionary *(*)(id,SEL,NSString *,NSString *,NSError **))originalSummary)(index,selector,bundle,identifier,error);
}
static NSDictionary *ObservedPage(id index, SEL selector, NSString *bundle, NSDictionary *query, NSString *current, NSError **error) {
    pageReads++;
    return ((NSDictionary *(*)(id,SEL,NSString *,NSDictionary *,NSString *,NSError **))originalQuery)(index,selector,bundle,query,current,error);
}
static IMP originalPayloadRead;
static NSDictionary *ObservedPayloadRead(id cls, SEL selector, NSString *path, NSDictionary *info, NSArray *names, NSError **error) {
    payloadReads++;
    return ((NSDictionary *(*)(id,SEL,NSString *,NSDictionary *,NSArray *,NSError **))originalPayloadRead)(cls,selector,path,info,names,error);
}
static NSDictionary *IndexedFP(NSString *idfv,NSString *region) {
    NSMutableDictionary *value=[FP(idfv,region,NO)mutableCopy];
    value[@"configuration"]=@{@"Version":@1,@"Localization":@{@"Region":region,@"Language":@"fr-FR",@"TimeZone":@"Europe/Paris"},@"Network":@{@"Transport":@"auto"}};
    return value;
}
static NSDictionary *Page(SHDWAppStateStore *store,NSDictionary *query) {
    static NSUInteger call;call++;
    NSError *error=nil;NSDictionary *page=[store queryCatalogBundle:BID query:query error:&error];
    Check(page!=nil,[NSString stringWithFormat:@"query %lu %@ failed: %@",(unsigned long)call,query,error]);return page;
}
static NSDictionary *AppleTokenRecord(NSString *audience, NSString *email) {
    NSData *claims = [NSJSONSerialization dataWithJSONObject:@{@"iss":@"https://appleid.apple.com", @"aud":audience, @"sub":@"fixture-user", @"email":email} options:0 error:NULL];
    NSString *segment = [[claims base64EncodedStringWithOptions:0] stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"="]];
    segment = [[segment stringByReplacingOccurrencesOfString:@"+" withString:@"-"] stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    return @{@"acct":@"custom-login", @"v_Data":Bytes([NSString stringWithFormat:@"{\"token\":\"eyJhbGciOiJSUzI1NiJ9.%@.signature\"}",segment])};
}
int main(int argc,const char **argv) {@autoreleasepool {
    Check(argc==2,@"index integration arguments");NSString *base=@(argv[1]),*live=[base stringByAppendingPathComponent:@"live"],*root=[base stringByAppendingPathComponent:@"backups"];Mk(live);Put(live,@"Documents/value",Bytes(@"saved"));
    FakeBackend *backend=[FakeBackend new];backend.calls=[NSMutableArray new];backend.keychain=@[];backend.preferences=@{};
    backend.target=@{@"bundleID":BID,@"token":@"fixture",@"version":@"3.2",@"build":@"42",@"containers":@{@"data":live},@"keychainGroups":@[]};
    NSError *error=nil;SHDWAppStateStore *store=[[SHDWAppStateStore alloc]initWithRoot:root backend:backend error:&error];Check(store!=nil,error.localizedDescription);
    __block NSString *current=A;store.currentIdentityProvider=^NSString *(NSString *bundle){(void)bundle;return current;};
    NSArray *ids=@[A,B,C],*regions=@[@"FR",@"GB",@"FR"],*titles=@[@"Été Paris",@"London",@"Paris second"];
    NSString *relay=@"signin-fixture@privaterelay.appleid.com";
    NSString *firstAppleID=@"first@example.com";
    backend.icloudAppleID=firstAppleID;
    NSDictionary *oldEmail=@{@"acct":@"unrelated-key", @"v_Data":Bytes(@"alternate@private.icloud.com")};
    NSDictionary *relayRecord=@{@"v_Data":Bytes(relay)};
    NSArray *keychainBySnapshot=@[@[oldEmail,AppleTokenRecord(BID,relay)],
        @[oldEmail,AppleTokenRecord(@"other.fixture", @"alternate@private.icloud.com")],@[oldEmail,relayRecord]];
    for(NSUInteger i=0;i<ids.count;i++){
        backend.fingerprint=IndexedFP(ids[i],regions[i]);backend.keychain=keychainBySnapshot[i];Reset(backend);
        NSDictionary *manifest=[store backupBundle:BID metadata:@{@"title":titles[i],@"note":i==1?@"SUMMER travel":@""} error:&error];
        Check(manifest!=nil,error.localizedDescription);
        Check(i==2?!manifest[@"appleRelayEmail"]:[manifest[@"appleRelayEmail"]isEqual:i==0?relay:@"alternate@private.icloud.com"],@"unexpected relay email in manifest");
        Check(i==0?[manifest[@"icloudAppleID"]isEqual:firstAppleID]:!manifest[@"icloudAppleID"],@"only target Apple sign-in can capture the primary iCloud account");
    }
    Check(backend.icloudReads==1,@"other backups looked up the iCloud account");
    backend.icloudAppleID=@"later@example.com";
    NSString *secondBundle=@"other.state.fixture",*secondApp=[root stringByAppendingPathComponent:secondBundle];
    Check([NSFileManager.defaultManager copyItemAtPath:[root stringByAppendingPathComponent:BID] toPath:secondApp error:&error],@"second application legacy backup fixture");
    for(NSString *idfv in ids){NSString *manifestPath=[[[secondApp stringByAppendingPathComponent:@"snapshots"]stringByAppendingPathComponent:idfv]stringByAppendingPathComponent:@"manifest.plist"];NSMutableDictionary *manifest=[[NSDictionary dictionaryWithContentsOfFile:manifestPath]mutableCopy];manifest[@"bundleID"]=secondBundle;Check([manifest writeToFile:manifestPath atomically:YES]&&!chmod(manifestPath.fileSystemRepresentation,0600),@"second app manifest identity");}
    NSString *lockedManifestPath=SnapshotPath(root,A,@"manifest.plist");
    NSMutableDictionary *lockedManifest=[[NSDictionary dictionaryWithContentsOfFile:lockedManifestPath]mutableCopy];lockedManifest[@"deleteLocked"]=@YES;
    Check([lockedManifest writeToFile:lockedManifestPath atomically:YES]&&!chmod(lockedManifestPath.fileSystemRepresentation,0600),@"prepare deletion-locked manifest");
    NSString *indexPath=[root stringByAppendingPathComponent:@".index"];
    if([NSFileManager.defaultManager fileExistsAtPath:indexPath])Check([NSFileManager.defaultManager removeItemAtPath:indexPath error:&error],@"prepare legacy backups without an index");
    NSMutableDictionary *before=[NSMutableDictionary new];for(NSString *bundle in @[BID,secondBundle])for(NSString *idfv in ids)for(NSString *name in @[@"manifest.plist",@"data.tar.zst",@"state.tar.zst"]){NSString *path=[[[[root stringByAppendingPathComponent:bundle]stringByAppendingPathComponent:@"snapshots"]stringByAppendingPathComponent:idfv]stringByAppendingPathComponent:name];before[path]=[NSData dataWithContentsOfFile:path];}
    Method method=class_getClassMethod(SHDWStateArchive.class,@selector(readPayloadsAtPath:info:names:error:));originalPayloadRead=method_getImplementation(method);method_setImplementation(method,(IMP)ObservedPayloadRead);
    NSDictionary *overview = [store backupOverviewBundle:BID error:&error];
    Check([overview[@"backup_count"] isEqual:@3] && payloadReads == 6, @"overview missed legacy snapshots before first page");
    Check([[store backupOverviewBundle:BID error:&error][@"backup_count"] isEqual:@3] && payloadReads == 6, @"warm overview rescanned archives");
    Method queryMethod = class_getInstanceMethod(SHDWAppStateIndex.class, @selector(queryBundle:query:currentIDFV:error:));
    originalQuery = method_setImplementation(queryMethod, (IMP)ObservedPage);
    Method summaryMethod = class_getInstanceMethod(SHDWAppStateIndex.class,@selector(summaryForBundle:idfv:error:));
    originalSummary = method_setImplementation(summaryMethod,(IMP)ObservedSummary);
    NSDictionary *page=Page(store,@{@"limit":@1});Check([page[@"total"]isEqual:@3]&&[page[@"items"]count]==1&&[page[@"hasMore"]boolValue],@"initial pagination");Check([page[@"items"][0][@"idfv"]isEqual:A],@"active backup not first");Check(page[@"items"][0][@"deleteLocked"]==(__bridge id)kCFBooleanTrue&&page[@"currentSnapshot"][@"deleteLocked"]==(__bridge id)kCFBooleanTrue,@"migration lost manifest deletion lock or boolean type");Check(payloadReads==6,@"initial migration did not read all applications identity payloads");
    Check([page[@"items"][0][@"appleRelayEmail"]isEqual:relay]&&[page[@"currentSnapshot"][@"appleRelayEmail"]isEqual:relay],@"index rebuild lost relay email");
    Check([page[@"currentSnapshot"][@"icloudAppleID"]isEqual:firstAppleID],@"index rebuild lost first iCloud Apple ID");
    for(NSString *path in before)Check([before[path]isEqual:[NSData dataWithContentsOfFile:path]],@"index changed original backup bytes");
    Check(summaryReads==0,@"page re-read its own active row from the index");
    method_setImplementation(summaryMethod, originalSummary);
    NSDictionary *contextResult=[store environmentStateForBundle:BID selectedIDFV:B.lowercaseString error:&error];
    Check([contextResult[@"currentSnapshot"] isEqual:page[@"currentSnapshot"]] &&
          [contextResult[@"selectedSnapshot"][@"idfv"] isEqual:B] && !contextResult[@"selectedSnapshot"][@"Fingerprint_Data"] &&
          !contextResult[@"items"] && !contextResult[@"total"] && !contextResult[@"hasMore"] && !contextResult[@"nextOffset"],
          @"exact lookup lost off-page selection or loaded page data");
    contextResult=[store environmentStateForBundle:BID selectedIDFV:A error:&error];
    Check([contextResult[@"selectedSnapshot"] isEqual:contextResult[@"currentSnapshot"]], @"current selection mismatch");
    contextResult=[store environmentStateForBundle:BID selectedIDFV:nil error:&error];
    Check(!contextResult[@"selectedSnapshot"] && !contextResult[@"items"] && payloadReads==6, @"context query read archives or a page");
    NSString *absent=NSUUID.UUID.UUIDString;
    contextResult=[store environmentStateForBundle:BID selectedIDFV:absent error:&error];
    Check([contextResult[@"selectedSnapshot"] isEqual:@{}] && !error, @"missing selection inherited another row");
    contextResult=[store environmentStateForBundle:@"other.missing" selectedIDFV:A error:&error];
    Check([contextResult[@"selectedSnapshot"] isEqual:@{}] && ![contextResult[@"currentSnapshot"] count] && !contextResult[@"items"],
          @"missing bundle returned stale records");
    Check(![store environmentStateForBundle:BID selectedIDFV:@"bad" error:&error] &&
          [error.userInfo[@"errorCode"] isEqual:@"invalid_request"], @"malformed ID accepted");
    error=nil;
    Check(pageReads == 1, @"a point lookup executed a page/count query");
    method_setImplementation(queryMethod, originalQuery);
    current=@"";
    NSDictionary *withoutCurrent=Page(store,@{});
    Check([withoutCurrent[@"items"] count]==3 && [withoutCurrent[@"total"] isEqual:@3] &&
          [withoutCurrent[@"currentIDFV"] isEqual:@""] && [withoutCurrent[@"currentSnapshot"] isEqual:@{}],
          @"a blank current identity should leave all backups visible and none selected");
    NSDictionary *savedWithoutActive=[store environmentStateForBundle:BID selectedIDFV:B error:&error];
    Check(!error && [savedWithoutActive[@"currentSnapshot"] isEqual:@{}] &&
          [savedWithoutActive[@"selectedSnapshot"][@"idfv"] isEqual:B], @"point lookup required an active environment");
    Check(![store environmentStateForBundle:BID selectedIDFV:@"" error:&error] &&
          [error.userInfo[@"errorCode"] isEqual:@"invalid_request"], @"blank requested ID accepted");
    error=nil;
    current=A;
    NSDictionary *emptyPage = [store queryCatalogBundle:@"other.missing" query:@{@"offset":@100} error:&error];
    Check(!error && [emptyPage[@"items"] isEqual:@[]] && [emptyPage[@"total"] isEqual:@0] &&
          [emptyPage[@"nextOffset"] isEqual:@100] && [emptyPage[@"hasMore"] isEqual:@NO],
          @"missing bundle did not preserve offset for an empty continuation");
    for (NSString *path in before)
        Check([before[path] isEqual:[NSData dataWithContentsOfFile:path]], @"point lookup changed a backup");
    NSDictionary *detail=[store backupDetailBundle:BID idfv:A error:&error];
    Check(detail && [detail[@"Fingerprint_Data"]isKindOfClass:NSData.class] && [detail[@"idfv"]isEqual:A],@"indexed detail must return the saved fingerprint BLOB");
    NSDictionary *decoded=[NSPropertyListSerialization propertyListWithData:detail[@"Fingerprint_Data"] options:0 format:NULL error:&error];
    SHDWAppStateIndex *rawIndex=[[SHDWAppStateIndex alloc]initWithRoot:root ownerUID:geteuid() ownerGID:getegid() error:&error];
    NSDictionary *rawIndexed=[rawIndex entryForBundle:BID idfv:A rawData:YES error:&error];
    Check([rawIndexed[@"Fingerprint_Data"]isEqual:detail[@"Fingerprint_Data"]],@"detail must preserve the indexed BLOB bytes exactly");[rawIndex close];
    Check([decoded[@"VendorIdentifier"]isEqual:A] && payloadReads==6,@"detail decoded wrong fingerprint or reopened an archive");
    Check(!page[@"items"][0][@"Fingerprint_Data"] && page[@"items"][0][@"Fingerprint_Config"],@"list must retain JSON config and omit the fingerprint BLOB");
    error=nil;Check(![store backupDetailBundle:BID idfv:@"invalid" error:&error]&&[error.userInfo[@"errorCode"]isEqual:@"invalid_request"],@"invalid detail identity accepted");
    error=nil;Check(![store backupDetailBundle:BID idfv:@"99999999-9999-4999-8999-999999999999" error:&error]&&[error.userInfo[@"errorCode"]isEqual:@"snapshot_unavailable"],@"missing indexed detail accepted");error=nil;
    NSUInteger warm=payloadReads;NSDictionary *other=[store queryCatalogBundle:secondBundle query:@{} error:&error];Check([other[@"total"]isEqual:@3]&&payloadReads==warm,@"initial migration omitted other applications");
    Check(other[@"items"][0][@"deleteLocked"]==(__bridge id)kCFBooleanFalse,@"legacy manifest deletion lock did not default false");
    page=Page(store,@{@"refresh":@YES});Check(payloadReads==warm,@"normal refresh repeated archive migration");
    page=Page(store,@{@"search":@"missing"});Check([page[@"total"]isEqual:@0]&&[page[@"currentSnapshot"][@"idfv"]isEqual:A]&&[page[@"currentIDFV"]isEqual:A],@"filtered query lost active backup or identity");
    page=Page(store,@{@"search":@"  summer  "});Check([page[@"total"]isEqual:@1]&&[page[@"items"][0][@"idfv"]isEqual:B],@"title/note case-insensitive search");
    Check([page[@"items"][0][@"appleRelayEmail"]isEqual:@"alternate@private.icloud.com"],@"index lost plain relay email");
    Check([Page(store,@{@"search":relay})[@"total"]isEqual:@0],@"backup search included relay email");
    page=Page(store,@{@"expression":@"region = ?",@"args":@[@"FR"],@"limit":@1,@"offset":@1});Check([page[@"total"]isEqual:@2]&&[page[@"items"]count]==1&&! [page[@"hasMore"]boolValue],@"JSON region filtering and second page");Check(payloadReads==warm,@"warm search/list decoded state archives");
    for(NSDictionary *query in @[@{@"limit":@0},@{@"limit":@YES},@{@"offset":@(-1)},@{@"limit":@201},@{@"search":@42},@{@"refresh":@1},@{@"unknown":@YES}]){error=nil;Check(![store queryCatalogBundle:BID query:query error:&error]&&[error.userInfo[@"errorCode"]isEqual:@"invalid_request"],@"malformed query accepted");}
    Check([store editBundle:BID idfv:A metadata:@{@"title":@"Renamed",@"note":@"updated note"} error:&error],error.localizedDescription);page=Page(store,@{@"search":@"renamed"});Check([page[@"total"]isEqual:@1],@"edit did not update index");Check(page[@"items"][0][@"deleteLocked"]==(__bridge id)kCFBooleanTrue,@"edit lost deletion lock");
    int heldLock=open([[root stringByAppendingPathComponent:@".index"]stringByAppendingPathComponent:@".lock"].fileSystemRepresentation,O_RDWR);Check(heldLock>=0&&!flock(heldLock,LOCK_EX|LOCK_NB),@"hold advisory index writer lock");
    Check(![store environmentStateForBundle:BID selectedIDFV:A error:&error] && error,
          @"contended index was reported as an empty or available environment");
    NSData *beforeBusy=[NSData dataWithContentsOfFile:SnapshotPath(root,A,@"manifest.plist")];error=nil;
    Check(![store editBundle:BID idfv:A metadata:@{@"title":@"Renamed after busy index",@"note":@"metadata committed\0tail"} error:&error]&&error!=nil,@"contended index gate did not reject before source write");
    Check([beforeBusy isEqual:[NSData dataWithContentsOfFile:SnapshotPath(root,A,@"manifest.plist")]],@"index contention changed source manifest before gate");
    Check(!flock(heldLock,LOCK_UN),@"release advisory index lock");close(heldLock);error=nil;
    Check([store editBundle:BID idfv:A metadata:@{@"title":@"Renamed after busy index",@"note":@"metadata committed\0tail"} error:&error],@"metadata retry after released index gate failed");
    warm=payloadReads;page=Page(store,@{@"refresh":@YES,@"search":@"busy index"});Check([page[@"total"]isEqual:@1]&&[page[@"items"][0][@"note"]isEqual:@"metadata committed\0tail"],@"committed metadata missing from index");Check(payloadReads==warm,@"warm refresh decoded archives after successful edit");
    page=Page(store,@{@"search":@"tail"});Check([page[@"total"]isEqual:@1],@"search truncated metadata at embedded NUL");
    current=C;backend.fingerprint=IndexedFP(C,@"FR");Check([store claimBundle:BID idfv:A error:&error]!=nil,error.localizedDescription);page=Page(store,@{@"search":@"renamed"});Check([page[@"items"][0][@"owner"]isEqual:@"rv"],@"claim did not update owner index");Check([store releaseBundle:BID idfv:A error:&error]!=nil,error.localizedDescription);
    current=B;backend.fingerprint=IndexedFP(B,@"GB");Reset(backend);Check([store restoreBundle:BID idfv:A saveCurrent:YES error:&error]!=nil,error.localizedDescription);current=A;page=Page(store,@{});Check([page[@"currentSnapshot"][@"status"]isEqual:SHDWBackupStatusRestored],@"restore completion status not persisted");
    Check([store editBusinessBundle:BID idfv:B business:@{@"businessStatus":@"dead",@"businessNote":@""} error:&error],error.localizedDescription);
    Check([store deleteBundle:BID idfv:B error:&error],error.localizedDescription);page=Page(store,@{});Check([page[@"total"]isEqual:@2],@"delete not removed from index");
    NSString *state=SnapshotPath(root,C,@"state.tar.zst"),*held=[state stringByAppendingString:@".held"];Check(!rename(state.fileSystemRepresentation,held.fileSystemRepresentation),@"temporarily remove source archive");page=Page(store,@{@"refresh":@YES,@"search":@"Paris second"});Check([page[@"items"][0][@"unavailable"]boolValue],@"refresh concealed missing source archive");
    Check([[[store environmentStateForBundle:BID selectedIDFV:C error:&error] objectForKey:@"selectedSnapshot"][@"unavailable"] boolValue],
          @"point lookup concealed missing source archive");
    Check(!rename(held.fileSystemRepresentation,state.fileSystemRepresentation),@"restore source archive");
    page=Page(store,@{@"refresh":@YES});Check([page[@"total"]isEqual:@2],@"refresh lost valid backup");current=@"44444444-4444-4444-8444-444444444444";page=Page(store,@{});Check([page[@"currentIDFV"]isEqual:current]&&![page[@"currentSnapshot"]count],@"unbacked current IDFV missing or presented as a saved backup");
    SHDWAppStateIndex *dirty=[[SHDWAppStateIndex alloc]initWithRoot:root ownerUID:geteuid() ownerGID:getegid() error:&error];Check(dirty!=nil,error.localizedDescription);Check([dirty markMigrationRequired:&error],@"mark interrupted index mutation");[dirty close];
    NSString *changedManifest=SnapshotPath(root,C,@"manifest.plist");NSMutableDictionary *changed=[[NSDictionary dictionaryWithContentsOfFile:changedManifest]mutableCopy];changed[@"title"]=@"Recovered Paris second";Check([changed writeToFile:changedManifest atomically:YES]&&!chmod(changedManifest.fileSystemRepresentation,0600),@"simulate source commit before index update");
    warm=payloadReads;
    overview = [store backupOverviewBundle:BID error:&error];
    Check([overview[@"backup_count"] isEqual:@2] && payloadReads == warm+5, @"overview skipped interrupted migration");
    page=Page(store,@{@"search":@"recovered"});Check([page[@"total"]isEqual:@1]&&payloadReads==warm+5,@"dirty index did not recover all applications exactly once");
    warm=payloadReads;page=Page(store,@{@"refresh":@YES});Check(payloadReads==warm,@"recovered index repeated archive migration");
    NSData *sourceAfterRecovery=[NSData dataWithContentsOfFile:changedManifest];NSString *database=[indexPath stringByAppendingPathComponent:@"backup-index.sqlite"];Check([Bytes(@"broken SQLite fixture")writeToFile:database atomically:NO],@"corrupt only index database fixture");
    warm=payloadReads;page=Page(store,@{@"refresh":@YES});Check([page[@"total"]isEqual:@2]&&payloadReads==warm+5,@"corrupt database did not rebuild all applications");
    current=A;page=Page(store,@{});Check(page[@"currentSnapshot"][@"deleteLocked"]==(__bridge id)kCFBooleanTrue,@"corrupt index rebuild lost manifest deletion lock");Check([sourceAfterRecovery isEqual:[NSData dataWithContentsOfFile:changedManifest]],@"cache corruption repair changed source manifest");
    warm=payloadReads;page=Page(store,@{@"refresh":@YES});Check(payloadReads==warm,@"repaired database repeated archive migration");
    backend.fingerprint=IndexedFP(A,@"FR");current=A;Reset(backend);
    Check([store backupAndResetBundle:BID expectedIDFV:A reset:^NSDictionary *(NSDictionary *target,NSError **failure){(void)target;(void)failure;NSMutableDictionary *fresh=[IndexedFP(@"44444444-4444-4444-8444-444444444444",@"FR")mutableCopy];fresh[@"locked"]=@YES;backend.fingerprint=fresh;return @{@"verified":@YES};} error:&error]!=nil,error.localizedDescription);
    current=backend.fingerprint[@"data"][@"VendorIdentifier"];page=Page(store,@{@"search":@"renamed"});Check([page[@"items"][0][@"status"]isEqual:SHDWBackupStatusBackedUp],@"backup/reset completion status lost");
    Check([page[@"items"][0][@"appleRelayEmail"]isEqual:relay],@"backup/reset lost relay email");
    Check([page[@"items"][0][@"icloudAppleID"]isEqual:firstAppleID]&&backend.icloudReads==1,@"replacement backup looked up or changed the first iCloud Apple ID");
    NSUInteger count=[Page(store,@{})[@"total"]unsignedIntegerValue];Reset(backend);NSString *discarded=current;
    Check([store discardAndResetBundle:BID expectedIDFV:discarded reset:^NSDictionary *(NSDictionary *target,NSError **failure){(void)target;(void)failure;NSMutableDictionary *fresh=[IndexedFP(@"55555555-5555-4555-8555-555555555555",@"FR")mutableCopy];fresh[@"locked"]=@YES;backend.fingerprint=fresh;return @{@"verified":@YES};} error:&error]!=nil,error.localizedDescription);current=backend.fingerprint[@"data"][@"VendorIdentifier"];
    Check([Page(store,@{})[@"total"]unsignedIntegerValue]==count,@"discard created a phantom backup index row");
    NSString *firstRoot=[base stringByAppendingPathComponent:@"first-reset-backups"];
    SHDWAppStateStore *firstStore=[[SHDWAppStateStore alloc]initWithRoot:firstRoot backend:backend error:&error];Check(firstStore!=nil,error.localizedDescription);backend.fingerprint=IndexedFP(A,@"FR");Reset(backend);
    firstStore.usesDirectoryBackups=YES;backend.icloudAppleID=nil;backend.keychain=@[AppleTokenRecord(BID,relay)];
    firstStore.currentIdentityProvider=^NSString *(NSString *bundle){(void)bundle;return backend.fingerprint[@"data"][@"VendorIdentifier"];};
    Check([firstStore backupAndResetBundle:BID expectedIDFV:A reset:^NSDictionary *(NSDictionary *target,NSError **failure){(void)target;(void)failure;NSMutableDictionary *fresh=[IndexedFP(B,@"GB")mutableCopy];fresh[@"locked"]=@YES;backend.fingerprint=fresh;return @{@"verified":@YES};} error:&error]!=nil,error.localizedDescription);
    page=Page(firstStore,@{});Check([page[@"items"]count]==1&&[page[@"items"][0][@"status"]isEqual:SHDWBackupStatusBackedUp],@"first backup/reset before any query lost lifecycle status");
    Check(!page[@"items"][0][@"icloudAppleID"]&&[page[@"items"][0][@"appleRelayEmail"]isEqual:relay]&&backend.icloudReads==2,@"missing iCloud account blocked backup or gained an Apple ID");
    NSString *businessRoot=[base stringByAppendingPathComponent:@"business-backups"];
    SHDWAppStateStore *businessStore=[[SHDWAppStateStore alloc]initWithRoot:businessRoot backend:backend error:&error];Check(businessStore!=nil,error.localizedDescription);
    __block NSString *businessCurrent=A;businessStore.currentIdentityProvider=^NSString *(NSString *bundle){(void)bundle;return businessCurrent;};
    backend.fingerprint=IndexedFP(A,@"GB");Reset(backend);
    Check([businessStore backupBundle:BID metadata:@{@"title":@"Business fixture",@"note":@"Snapshot note"} error:&error]!=nil,error.localizedDescription);
    NSMutableDictionary *businessFiles=[NSMutableDictionary new];for(NSString *name in @[@"manifest.plist",@"data.tar.zst",@"state.tar.zst"])businessFiles[name]=[NSData dataWithContentsOfFile:SnapshotPath(businessRoot,A,name)];
    NSDictionary *business=@{@"businessStatus":@"ordered",@"orderedAt":@1796364000.5,@"businessNote":@"Business note: waiting for shipment"};
    Check([businessStore editBusinessBundle:BID idfv:A business:business error:&error],error.localizedDescription);
    for(NSString *name in businessFiles)Check([businessFiles[name]isEqual:[NSData dataWithContentsOfFile:SnapshotPath(businessRoot,A,name)]],@"business edit changed snapshot bytes");
    page=Page(businessStore,@{@"expression":@"businessStatus = ? AND orderedAt >= ? AND orderedAt < ?",@"args":@[@"ordered",@1796364000,@1796364001],@"search":@"waiting for shipment",@"sortBy":@"orderedAt"});
    Check([page[@"total"]isEqual:@1],@"business query did not match state/note/order date");
    NSDictionary *businessRow=page[@"items"][0];
    Check([businessRow[@"businessNote"]isEqual:business[@"businessNote"]]&&[businessRow[@"note"]isEqual:@"Snapshot note"],@"business note mixed with snapshot note");
    Check([businessRow[@"orderedAt"]timeIntervalSince1970]==1796364000.5&&[businessRow[@"businessUpdatedAt"]isKindOfClass:NSDate.class],@"business dates not persisted");
    NSDate *businessUpdated=businessRow[@"businessUpdatedAt"];
    Check([businessStore editBundle:BID idfv:A metadata:@{@"title":@"Business renamed",@"note":@"Renamed snapshot note"} error:&error],error.localizedDescription);
    backend.fingerprint=IndexedFP(A,@"GB");Reset(backend);
    Check([businessStore backupBundle:BID metadata:nil error:&error]!=nil,error.localizedDescription);
    page=Page(businessStore,@{});businessRow=page[@"currentSnapshot"];
    Check([businessRow[@"businessStatus"]isEqual:@"ordered"]&&[businessRow[@"businessNote"]isEqual:business[@"businessNote"]]&&[businessRow[@"orderedAt"]timeIntervalSince1970]==1796364000.5&&[businessRow[@"businessUpdatedAt"]isEqual:businessUpdated],@"replacement backup or rename reset business information");
    Check([businessRow[@"title"]isEqual:@"Business renamed"]&&[businessRow[@"note"]isEqual:@"Renamed snapshot note"],@"business preservation stopped normal backup metadata update");
    SHDWAppStateIndex *businessIndex=[[SHDWAppStateIndex alloc]initWithRoot:businessRoot ownerUID:geteuid() ownerGID:getegid() error:&error];Check(businessIndex&&[businessIndex markMigrationRequired:&error],@"mark business index dirty");[businessIndex close];
    businessRow=Page(businessStore,@{})[@"currentSnapshot"];
    Check([businessRow[@"businessNote"]isEqual:business[@"businessNote"]]&&[businessRow[@"businessStatus"]isEqual:@"ordered"],@"index reconciliation reset business information");
    Check([businessStore editBusinessBundle:BID idfv:A business:@{@"businessStatus":@"dead",@"orderedAt":@1796364000.5,@"businessNote":@"Account no longer available"} error:&error],error.localizedDescription);
    businessRow=Page(businessStore,@{})[@"currentSnapshot"];Check([businessRow[@"businessStatus"]isEqual:@"dead"]&&[businessRow[@"orderedAt"]timeIntervalSince1970]==1796364000.5,@"dead status lost order date");
    for(NSDictionary *invalid in @[@{},@{@"businessStatus":@"bad",@"businessNote":@""},@{@"businessStatus":@"ordered",@"businessNote":@"",@"orderedAt":@YES},@{@"businessStatus":@"ordered",@"businessNote":@"",@"orderedAt":@(-1)},@{@"businessStatus":@"ordered",@"businessNote":@"",@"businessUpdatedAt":@1}]){
        error=nil;Check(![businessStore editBusinessBundle:BID idfv:A business:invalid error:&error]&&[error.userInfo[@"errorCode"]isEqual:@"invalid_request"],@"invalid business payload accepted");
    }
    error=nil;Check(![businessStore editBusinessBundle:BID idfv:B business:business error:&error],@"business edit created a phantom snapshot");
    businessCurrent=B;backend.fingerprint=IndexedFP(B,@"GB");Check([businessStore claimBundle:BID idfv:A error:&error]!=nil,error.localizedDescription);
    error=nil;Check(![businessStore editBusinessBundle:BID idfv:A business:business error:&error]&&[error.userInfo[@"errorCode"]isEqual:@"ownership_conflict"],@"phone edited RV-controlled business information");
    Check([businessStore releaseBundle:BID idfv:A error:&error]!=nil,error.localizedDescription);businessCurrent=A;
    Check([businessStore editBusinessBundle:BID idfv:A business:@{@"businessStatus":@"unset",@"businessNote":@""} error:&error],error.localizedDescription);
    businessRow=Page(businessStore,@{})[@"currentSnapshot"];Check(!businessRow[@"orderedAt"]&&[businessRow[@"businessNote"]isEqual:@""],@"explicit business clear retained an old date/note");
    method_setImplementation(method,originalPayloadRead);
    puts("app-state index integration: immutable existing backups, one-time identity extraction, paging/search/JSON region, active lookup, validation, edit/claim/delete/restore and missing-source checks, busy gates and unified interrupted/corrupt migration recovery passed");
}return 0;}
'''
prefix=fixtures["archive_prefix"]()
with tempfile.TemporaryDirectory(prefix="shadow-state-index-integration-") as directory:
    temp=Path(directory);source=temp/"main.m";source.write_text(harness)
    command=["xcrun","--sdk","macosx","clang","-fobjc-arc","-fblocks","-O1","-Wall","-Wextra","-Werror","-Wno-unused-function","-Wno-deprecated-declarations","-fsanitize=address,undefined","-framework","Foundation","-I"+str(prefix/"include"),"-I"+str(ROOT/"src/AppState"),"-L"+str(prefix/"lib"),"-Wl,-rpath,"+str(prefix/"lib"),str(source),str(ROOT/"src/AppState/Archive.m"),str(ROOT/"src/AppState/State.m"),str(ROOT/"src/AppState/Index.m"),str(ROOT/"src/AppState/DirectoryExchange.c"),"-larchive","-lzstd","-lsqlite3","-o",str(temp/"test")]
    zstd=next((Path(p)for p in [os.environ.get("ZSTD_PREFIX",""),"/opt/homebrew/opt/zstd","/usr/local/opt/zstd"]if p and Path(p,"lib").exists()),None)
    if zstd:command += ["-L"+str(zstd/"lib"),"-Wl,-rpath,"+str(zstd/"lib")]
    subprocess.run(command,check=True)
    subprocess.run([str(temp/"test"),str(temp/"fixtures")],check=True,env=dict(os.environ,ASAN_OPTIONS="detect_leaks=0:abort_on_error=1",UBSAN_OPTIONS="halt_on_error=1"))
