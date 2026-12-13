#!/usr/bin/env python3
"""Run production IDFA and ATT hooks through the native Objective-C runtime."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile

if sys.platform != "darwin":
    raise SystemExit("This optional check requires macOS Foundation")
root = Path(__file__).resolve().parents[1]
hook = (root / "src/ShadowCore.dylib/hooks/Universal/FingerprintAdvertising.x").read_text()
hook = "\n".join(line for line in hook.splitlines() if not line.startswith("#import"))
hook = hook.replace("NSUserDefaults.standardUserDefaults", "fixtureDefaults")
notifications = (root / "src/ShadowCore.dylib/hooks/Universal/FingerprintNotifications.x").read_text()
notifications = "\n".join(line for line in notifications.splitlines() if not line.startswith("#import"))
notifications = notifications.replace("NSUserDefaults.standardUserDefaults", "fixtureDefaults")
source = r'''
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <Shadow/FingerprintAdvertising.h>
#include <assert.h>
#include <dispatch/dispatch.h>
static BOOL enabled=YES, reject;
static unsigned depth, nativeCalls, nativeRequests;
static NSUInteger nativeStatus;
static NSString *mode=@"perApp";
static NSString *saved=@"22222222-2222-4222-8222-222222222222";
static BOOL legacyProfile;
static NSUInteger authorizationVersion=2;
@interface AdvertisingDefaults:NSUserDefaults
@property(strong) NSMutableDictionary *values;
@property NSUInteger writes;
@property BOOL failSync;
@end
@implementation AdvertisingDefaults
- (instancetype)init { if((self=[super init]))_values=[NSMutableDictionary new];return self; }
- (id)objectForKey:(NSString *)key {return self.values[key];}
- (void)setObject:(id)value forKey:(NSString *)key {self.writes++;self.values[key]=value;}
- (void)removeObjectForKey:(NSString *)key {self.writes++;[self.values removeObjectForKey:key];}
- (BOOL)synchronize {return !self.failSync;}
@end
static AdvertisingDefaults *fixtureDefaults;
static NSUUID *nativeUUID;
static id currentManager;
static BOOL shdw_fingerprint_is_enabled(void) { return enabled; }
@interface Shadow:NSObject
+ (BOOL)shdwIsInternalRead;
@end
@implementation Shadow
+ (BOOL)shdwIsInternalRead { errno=EINTR;return depth!=0; }
@end
static void Leave(BOOL *active) { (void)active;depth--; }
#define SHADOW_INTERNAL_SCOPE for(BOOL active __attribute__((cleanup(Leave)))=(++depth,YES);active;active=NO)
static NSDictionary *SHDWFingerprintConfig(NSString *bundle) {
    assert(depth && [bundle isEqual:@"advertising.fixture"]);
    return mode ? @{@"Advertising":@{@"Mode":mode}} : @{};
}
static NSDictionary *SHDWFingerprintData(NSString *bundle) {
    assert(depth && [bundle isEqual:@"advertising.fixture"]);
    return saved ? (legacyProfile ? @{@"AdvertisingIdentifier":saved} : @{@"AdvertisingIdentifier":saved,@"ATTVersion":@(authorizationVersion)}) : @{};
}
@interface SHDWHookSession:NSObject
@property(strong) NSMutableArray *pending;
@property NSUInteger attempts;
- (BOOL)performWhenTargetAvailable:(BOOL (^)(SHDWHookSession *))attempt;
- (BOOL)hookMessageInClass:(Class)cls withSelector:(SEL)selector withReplacement:(void *)replacement outOldPtr:(void **)original;
- (void)drain;
@end
@implementation SHDWHookSession
- (instancetype)init { if((self=[super init])) _pending=[NSMutableArray new];return self; }
- (BOOL)performWhenTargetAvailable:(BOOL (^)(SHDWHookSession *))attempt {
    BOOL done=attempt(self);if(!done)[self.pending addObject:[attempt copy]];return done;
}
- (void)drain { for(BOOL (^attempt)(SHDWHookSession *) in self.pending.copy) if(attempt(self))[self.pending removeObjectIdenticalTo:attempt]; }
- (BOOL)hookMessageInClass:(Class)cls withSelector:(SEL)selector withReplacement:(void *)replacement outOldPtr:(void **)original {
    self.attempts++;if(reject){*original=NULL;return NO;}
    Method method=class_getInstanceMethod(cls,selector);assert(method);
    *original=(void *)method_getImplementation(method);
    if(!class_addMethod(cls,selector,(IMP)replacement,method_getTypeEncoding(method)))
        method_setImplementation(class_getInstanceMethod(cls,selector),(IMP)replacement);
    return YES;
}
@end
''' + hook + '\n' + notifications + r'''
static id NativeIdentifier(id self,SEL selector){(void)self;(void)selector;nativeCalls++;errno=EIO;return nativeUUID;}
static BOOL NativeTracking(id self,SEL selector){(void)self;(void)selector;errno=EBUSY;return nativeStatus==3;}
static id NativeShared(id self,SEL selector){(void)self;(void)selector;errno=ERANGE;return currentManager;}
static NSUInteger NativeStatus(id self,SEL selector){(void)self;(void)selector;errno=EIO;return nativeStatus;}
static void NativeRequest(id self,SEL selector,void (^completion)(NSUInteger)) {
    (void)self;(void)selector;nativeRequests++;if(completion)completion(nativeStatus);errno=EBUSY;
}
static Class RegisterManager(const char *name,Class parent,BOOL override) {
    Class cls=objc_allocateClassPair(parent,name,0);assert(cls);
    if(override) {
        assert(class_addMethod(cls,sel_registerName("advertisingIdentifier"),(IMP)NativeIdentifier,"@@:"));
        assert(class_addMethod(cls,sel_registerName("isAdvertisingTrackingEnabled"),(IMP)NativeTracking,@encode(BOOL)[0]=='B'?"B@:":"c@:"));
    }
    objc_registerClassPair(cls);return cls;
}
static Class RegisterBase(void) {
    Class cls=RegisterManager("ASIdentifierManager",NSObject.class,YES);
    assert(class_addMethod(object_getClass(cls),sel_registerName("sharedManager"),(IMP)NativeShared,"@@:"));return cls;
}
static Class RegisterATT(void) {
    Class cls=objc_allocateClassPair(NSObject.class,"ATTrackingManager",0);assert(cls);
    NSString *encoding=[NSString stringWithFormat:@"%s@:",@encode(NSUInteger)];
    assert(class_addMethod(object_getClass(cls),sel_registerName("trackingAuthorizationStatus"),(IMP)NativeStatus,encoding.UTF8String));
    assert(class_addMethod(object_getClass(cls),sel_registerName("requestTrackingAuthorizationWithCompletionHandler:"),(IMP)NativeRequest,"v@:@?"));
    objc_registerClassPair(cls);return cls;
}
static id Shared(Class cls){return ((id (*)(id,SEL))objc_msgSend)(cls,sel_registerName("sharedManager"));}
static NSUUID *Read(id object){return ((id (*)(id,SEL))objc_msgSend)(object,sel_registerName("advertisingIdentifier"));}
static BOOL Tracking(id object){return ((BOOL (*)(id,SEL))objc_msgSend)(object,sel_registerName("isAdvertisingTrackingEnabled"));}
static NSUInteger Status(Class cls){return ((NSUInteger (*)(id,SEL))objc_msgSend)(cls,sel_registerName("trackingAuthorizationStatus"));}
static void Request(Class cls,void (^callback)(NSUInteger)){((void (*)(id,SEL,id))objc_msgSend)(cls,sel_registerName("requestTrackingAuthorizationWithCompletionHandler:"),callback);}
static void VerifyUUID(id object,NSString *expected) {
    NSUUID *uuid=Read(object);assert([uuid.UUIDString isEqual:expected]);
    uuid_t actual,wanted;[uuid getUUIDBytes:actual];[[[NSUUID alloc]initWithUUIDString:expected] getUUIDBytes:wanted];assert(!memcmp(actual,wanted,16));
}
void AdvertisingSwiftSetup(void) {
    fixtureDefaults=[AdvertisingDefaults new];
    SHDWHookSession *session=[SHDWHookSession new];
    nativeUUID=[[NSUUID alloc]initWithUUIDString:@"11111111-1111-4111-8111-111111111111"];
    Class base=RegisterBase();currentManager=[base new];RegisterATT();
    shdw_universal_fingerprint_advertising(session,@"advertising.fixture");
    fixtureDefaults.values[shdw_advertising_authorization_key]=@{@"environment":saved,@"status":@3};
}
NSUUID *AdvertisingFixtureUUID(void){return Read(currentManager);}

static unsigned notificationNativeRequests;
static NSInteger NativeNotificationStatus(id object, SEL selector) {(void)object;(void)selector;return 2;}
static void NativeNotificationRequest(id object, SEL selector, NSUInteger options, void (^callback)(BOOL,NSError *)) {
    (void)object;(void)selector;(void)options;notificationNativeRequests++;if(callback)callback(YES,nil);
}
static NSInteger NotificationStatus(id settings) {
    return ((NSInteger (*)(id,SEL))objc_msgSend)(settings,sel_registerName("authorizationStatus"));
}
static void NotificationRequest(id center,void (^callback)(BOOL,NSError *)) {
    ((void (*)(id,SEL,NSUInteger,id))objc_msgSend)(center,sel_registerName("requestAuthorizationWithOptions:completionHandler:"),7,callback);
}
static void CheckNotifications(Class att, SHDWHookSession *session, const char *test) {
    enabled=NO;shdw_universal_fingerprint_notifications(session,@"advertising.fixture");assert(!session.pending.count);
    enabled=YES;shdw_universal_fingerprint_notifications(session,@"advertising.fixture");assert(session.pending.count==2);
    Class settingsClass=objc_allocateClassPair(NSObject.class,"UNNotificationSettings",0);assert(settingsClass);objc_registerClassPair(settingsClass);
    [session drain];assert(session.pending.count==2);
    NSString *statusType=[NSString stringWithFormat:@"%s@:",@encode(NSInteger)];
    assert(class_addMethod(settingsClass,sel_registerName("authorizationStatus"),(IMP)NativeNotificationStatus,statusType.UTF8String));
    [session drain];assert(session.pending.count==1);
    Class centerClass=objc_allocateClassPair(NSObject.class,"UNUserNotificationCenter",0);assert(centerClass);
    NSString *requestType=[NSString stringWithFormat:@"v@:%s@?",@encode(NSUInteger)];
    assert(class_addMethod(centerClass,sel_registerName("requestAuthorizationWithOptions:completionHandler:"),(IMP)NativeNotificationRequest,requestType.UTF8String));objc_registerClassPair(centerClass);
    [session drain];assert(!session.pending.count);
    NSUInteger attempts=session.attempts;shdw_universal_fingerprint_notifications(session,@"advertising.fixture");[session drain];assert(attempts==session.attempts);
    id settings=[settingsClass new],center=[centerClass new];
    if(!strcmp(test,"notifications-legacy") || !strcmp(test,"notifications-v1")) {
        legacyProfile=!strcmp(test,"notifications-legacy");authorizationVersion=1;
        assert(NotificationStatus(settings)==1 && fixtureDefaults.writes==0);
        NotificationRequest(center,^(BOOL allowed,NSError *error){assert(!allowed&&!error&&fixtureDefaults.writes==0&&!notificationNativeRequests);puts("notifications: legacy and version 1 remain denied without new state");exit(0);});dispatch_main();
    }
    enabled=NO;assert(NotificationStatus(settings)==2);NotificationRequest(center,^(BOOL allowed,NSError *error){assert(allowed&&!error);});enabled=YES;
    depth++;assert(NotificationStatus(settings)==2);NotificationRequest(center,^(BOOL allowed,NSError *error){assert(allowed&&!error);});depth--;assert(notificationNativeRequests==2);
    assert(NotificationStatus(settings)==0 && !fixtureDefaults.writes);
    fixtureDefaults.values[shdw_notifications_key]=@{@"environment":saved,@"status":@3,@"zeroStatus":@2,@"notificationStatus":@YES};
    assert(NotificationStatus(settings)==0);
    fixtureDefaults.values[shdw_notifications_key]=@{@"environment":saved,@"status":@3,@"zeroStatus":@2};
    if(!strcmp(test,"notifications-fail")){
        fixtureDefaults.failSync=YES;
        NSDictionary *before=[fixtureDefaults.values copy];
        NotificationRequest(center,^(BOOL allowed,NSError *error){assert(!allowed&&error&&NotificationStatus(settings)==0&&[fixtureDefaults.values isEqual:before]);puts("notifications: persistence failure rolls back and reports an error");exit(0);});dispatch_main();
    }
    if(!strcmp(test,"notifications-concurrent")) [fixtureDefaults.values removeAllObjects];
    __block NSUInteger callbacks=0;
    NSTimeInterval started=NSProcessInfo.processInfo.systemUptime;
    void (^done)(void)=^{
        if(callbacks!=3)return;
        NSDictionary *entry=fixtureDefaults.values[shdw_notifications_key];
        assert([entry[@"notificationStatus"] isEqual:@1]&&[entry[@"status"] isEqual:@3]);
        assert(fixtureDefaults.writes==(!strcmp(test,"notifications-concurrent")?2:1));
        NSDictionary *persisted=[fixtureDefaults.values copy];fixtureDefaults=[AdvertisingDefaults new];fixtureDefaults.values=[persisted mutableCopy];
        assert(NotificationStatus(settings)==1);
        NSString *old=saved;saved=@"33333333-3333-4333-8333-333333333333";assert(NotificationStatus(settings)==0);saved=old;assert(NotificationStatus(settings)==1);
        NotificationRequest(center,^(BOOL allowed,NSError *error){assert(!allowed&&!error&&fixtureDefaults.writes==0);puts("notifications: initial/pending/denied, delay, reload, repeat/nil/concurrent requests, ATT coexistence and native forwarding passed");exit(0);});
    };
    NotificationRequest(center,nil);
    for(int i=0;i<2;i++) NotificationRequest(center,^(BOOL allowed,NSError *error){assert(!allowed&&!error&&NotificationStatus(settings)==1&&NSProcessInfo.processInfo.systemUptime-started>=0.3);callbacks++;done();});
    Request(att,^(NSUInteger status){assert(status==3);callbacks++;done();});
    assert(NotificationStatus(settings)==0 && callbacks==0 && fixtureDefaults.writes==0);
    dispatch_async(dispatch_get_main_queue(),^{assert(NotificationStatus(settings)==0);});
    dispatch_main();
}

int main(int argc,const char *argv[]) { @autoreleasepool {
    fixtureDefaults=[AdvertisingDefaults new];
    reject=argc>1 && !strcmp(argv[1],"reject");
    nativeUUID=[[NSUUID alloc]initWithUUIDString:@"11111111-1111-4111-8111-111111111111"];
    SHDWHookSession *session=[SHDWHookSession new];
    enabled=NO;shdw_universal_fingerprint_advertising(session,@"advertising.fixture");assert(!session.pending.count);
    enabled=YES;shdw_universal_fingerprint_advertising(session,@"advertising.fixture");assert(session.pending.count==3);
    Class base=RegisterBase();Class middle=RegisterManager("AdvertisingMiddle",base,YES);Class concrete=RegisterManager("AdvertisingConcrete",middle,NO);
    currentManager=[concrete new];[session drain];assert(session.pending.count==2);
    if(!reject) VerifyUUID(Shared(base),@"00000000-0000-0000-0000-000000000000");
    Class att=objc_allocateClassPair(NSObject.class,"ATTrackingManager",0);assert(att);objc_registerClassPair(att);
    [session drain];assert(session.pending.count==2);
    NSString *statusEncoding=[NSString stringWithFormat:@"%s@:",@encode(NSUInteger)];
    assert(class_addMethod(object_getClass(att),sel_registerName("trackingAuthorizationStatus"),(IMP)NativeStatus,statusEncoding.UTF8String));
    [session drain];assert(session.pending.count==1);
    NSUInteger statusAttempts=session.attempts;
    [session drain];assert(session.attempts==statusAttempts);
    assert(class_addMethod(object_getClass(att),sel_registerName("requestTrackingAuthorizationWithCompletionHandler:"),(IMP)NativeRequest,"v@:@?"));
    [session drain];assert(!session.pending.count);
    NSUInteger attempts=session.attempts;
    [session drain];shdw_universal_fingerprint_advertising(session,@"advertising.fixture");assert(session.attempts==attempts);
    if(reject){assert(Read(currentManager)==nativeUUID && Status(att)==nativeStatus);puts("advertising: clean refusal remains native");return 0;}
    if(argc>1&&!strncmp(argv[1],"notifications",13)) CheckNotifications(att,session,argv[1]);
    assert(Status(att)==0&&!Tracking(currentManager));
    assert(fixtureDefaults.writes==0);
    if(argc>1&&!strcmp(argv[1],"previous-version")){
        authorizationVersion=1;assert(Status(att)==0);mode=@"zero";assert(Status(att)==2);
        Request(att,^(NSUInteger value){assert(value==2&&fixtureDefaults.writes==0&&nativeRequests==0);authorizationVersion=2;assert(Status(att)==0);puts("advertising previous version: existing zero mode remains denied without authorizing again");exit(0);});dispatch_main();
    }
    if(argc>1&&!strcmp(argv[1],"legacy")){
        legacyProfile=YES;assert(Status(att)==3&&Tracking(currentManager));VerifyUUID(currentManager,saved);
        Request(att,^(NSUInteger value){assert(value==3&&fixtureDefaults.writes==0&&nativeRequests==0);mode=@"zero";assert(Status(att)==2);legacyProfile=NO;assert(Status(att)==0);puts("advertising legacy profile: perApp authorized/zero denied without new preferences or repeat authorization; new version starts undecided");exit(0);});dispatch_main();
    }
    if(argc>1&&!strcmp(argv[1],"zero-flow")){
        mode=@"zero";assert(Status(att)==0&&!Tracking(currentManager));VerifyUUID(currentManager,@"00000000-0000-0000-0000-000000000000");
        Request(att,^(NSUInteger value){
            assert(value==2&&Status(att)==2&&nativeRequests==0&&fixtureDefaults.writes==1);
            NSDictionary *persisted=[fixtureDefaults.values copy];fixtureDefaults=[AdvertisingDefaults new];fixtureDefaults.values=[persisted mutableCopy];assert(Status(att)==2);
            mode=@"perApp";assert(Status(att)==0);
            Request(att,^(NSUInteger allowed){
                assert(allowed==3&&Status(att)==3&&fixtureDefaults.writes==1);mode=@"zero";assert(Status(att)==2);
                Request(att,^(NSUInteger denied){assert(denied==2&&Status(att)==2&&fixtureDefaults.writes==1&&nativeRequests==0);VerifyUUID(currentManager,@"00000000-0000-0000-0000-000000000000");puts("advertising zero flow: undecided -> denied, reload, repeated request and independent perApp decision passed");exit(0);});
            });
        });assert(Status(att)==0);dispatch_main();
    }
    if(argc>1&&(!strcmp(argv[1],"allow-saved")||!strcmp(argv[1],"deny-saved"))){
        NSUInteger decided=!strcmp(argv[1],"allow-saved")?3:2;
        fixtureDefaults.values[shdw_advertising_authorization_key]=@{@"environment":saved,@"status":@(decided)};
        NSDictionary *persisted=[fixtureDefaults.values copy];fixtureDefaults=[AdvertisingDefaults new];fixtureDefaults.values=[persisted mutableCopy];
        assert(Status(att)==decided&&Tracking(currentManager)==(decided==3));
        VerifyUUID(currentManager,decided==3?saved:@"00000000-0000-0000-0000-000000000000");
        Request(att,^(NSUInteger value){
            assert(value==decided&&nativeRequests==0&&fixtureDefaults.writes==0);
            saved=@"33333333-3333-4333-8333-333333333333";assert(Status(att)==0&&!Tracking(currentManager));
            saved=@"22222222-2222-4222-8222-222222222222";assert(Status(att)==decided);
            [fixtureDefaults.values removeAllObjects];assert(Status(att)==0);puts("advertising saved decision: reload, allow/deny retention, environment isolation and preference cleanup passed");exit(0);
        });dispatch_main();
    }
    if(argc>1&&(!strcmp(argv[1],"fail")||!strcmp(argv[1],"zero-fail"))){
        if(!strcmp(argv[1],"zero-fail"))mode=@"zero";
        fixtureDefaults.failSync=YES;
        Request(att,^(NSUInteger value){assert(value==0&&Status(att)==0&&nativeRequests==0&&!fixtureDefaults.values.count);VerifyUUID(currentManager,@"00000000-0000-0000-0000-000000000000");puts("advertising failed persistence: remains undecided with zero IDFA");exit(0);});dispatch_main();
    }
    if(argc>1&&!strcmp(argv[1],"delay")){
        NSTimeInterval started=NSProcessInfo.processInfo.systemUptime;
        Request(att,^(NSUInteger value){
            assert(value==3 && NSProcessInfo.processInfo.systemUptime-started>=0.3);
            NSTimeInterval repeated=NSProcessInfo.processInfo.systemUptime;
            Request(att,^(NSUInteger again){
                assert(again==3 && NSProcessInfo.processInfo.systemUptime-repeated>=0.3);
                assert(fixtureDefaults.writes==1);
                puts("advertising delay: initial and saved callbacks wait at least 300ms without blocking the main queue");exit(0);
            });
        });
        dispatch_async(dispatch_get_main_queue(),^{assert(Status(att)==0 && fixtureDefaults.writes==0);});
        dispatch_main();
    }
    if(argc>1&&!strcmp(argv[1],"nil")){
        Request(att,nil);assert(Status(att)==0&&nativeRequests==0);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),dispatch_get_main_queue(),^{assert(Status(att)==3&&Tracking(currentManager)&&nativeRequests==0);VerifyUUID(currentManager,saved);puts("advertising nil callback: request still advances state asynchronously");exit(0);});
        dispatch_main();
    }
    fixtureDefaults.values[shdw_advertising_authorization_key]=@{@"environment":saved,@"status":@3,@"zeroStatus":@2};
    for(NSString *selected in @[@"perApp",@"zero",@"system"]) {
        mode=selected;
        for(NSUInteger status=0;status<4;status++) {
            nativeStatus=status;
            NSString *expected=[mode isEqual:@"perApp"]?saved:[mode isEqual:@"zero"]?@"00000000-0000-0000-0000-000000000000":nativeUUID.UUIDString;
            VerifyUUID([base new],expected);VerifyUUID(Shared(base),expected);
            errno=EDOM;assert(Status(att)==([mode isEqual:@"perApp"]?3:[mode isEqual:@"zero"]?2:status));
            assert(errno==([mode isEqual:@"system"]?EIO:EDOM));
            assert(Tracking(currentManager)==([mode isEqual:@"system"]?status==3:[mode isEqual:@"perApp"]));
        }
    }
    mode=@"perApp";nativeStatus=0;enabled=NO;assert(Read(currentManager)==nativeUUID && Status(att)==0);enabled=YES;
    depth++;assert(Read(currentManager)==nativeUUID && Status(att)==0 && !Tracking(currentManager));depth--;
    nativeUUID=[[NSUUID alloc]initWithUUIDString:@"00000000-0000-0000-0000-000000000000"];VerifyUUID(currentManager,saved);
    nativeUUID=nil;VerifyUUID(currentManager,saved);
    saved=@"bad";VerifyUUID(currentManager,@"00000000-0000-0000-0000-000000000000");saved=@"22222222-2222-4222-8222-222222222222";
    Class late=RegisterManager("AdvertisingLate",base,YES);currentManager=[late new];VerifyUUID(Shared(base),saved);
    NSInvocation *call=[NSInvocation invocationWithMethodSignature:[currentManager methodSignatureForSelector:sel_registerName("advertisingIdentifier")]];
    call.target=currentManager;call.selector=sel_registerName("advertisingIdentifier");[call invoke];__unsafe_unretained NSUUID *invoked=nil;[call getReturnValue:&invoked];assert([invoked.UUIDString isEqual:saved]);
    mode=@"system";nativeStatus=1;__block NSUInteger seen=99;Request(att,^(NSUInteger value){seen=value;});assert(seen==1 && nativeRequests==1);
    depth++;Request(att,^(NSUInteger value){seen=value;});depth--;assert(nativeRequests==2);
    __block unsigned callbacks=0;
    mode=@"perApp";[fixtureDefaults.values removeAllObjects];assert(Status(att)==0&&!Tracking(currentManager));VerifyUUID(currentManager,@"00000000-0000-0000-0000-000000000000");
    void (^finished)(void)=^{
        if(callbacks!=3)return;
        assert(!depth&&fixtureDefaults.writes==2);mode=@"perApp";assert(Status(att)==3&&Tracking(currentManager));VerifyUUID(currentManager,saved);Request(att,^(NSUInteger value){assert(value==3&&Status(att)==3&&nativeRequests==2&&fixtureDefaults.writes==2);puts("advertising runtime: initial/pending/authorized IDFA and ATT, concurrent/repeated callbacks, UUID bridge and native forwarding passed");exit(0);});
    };
    mode=@"perApp";Request(att,^(NSUInteger value){assert(value==3);callbacks++;finished();});
    Request(att,^(NSUInteger value){assert(value==3);callbacks++;finished();});
    assert(Status(att)==0&&!Tracking(currentManager));
    mode=@"zero";Request(att,^(NSUInteger value){assert(value==2);callbacks++;finished();});
    assert(!callbacks && nativeRequests==2);
} dispatch_main(); }
'''
with tempfile.TemporaryDirectory(prefix="shadow-advertising-runtime-") as directory:
    temporary=Path(directory)
    test,binary=temporary/"test.m",temporary/"test"
    test.write_text(source)
    flags=["xcrun","clang","-fobjc-arc","-fblocks","-Wall","-Wextra","-Werror","-fsanitize=address,undefined","-fno-omit-frame-pointer","-framework","Foundation","-I",str(root/"src/Shadow.framework/Headers")]
    subprocess.run(flags+[str(test),"-o",str(binary)],check=True)
    env=dict(os.environ,ASAN_OPTIONS="detect_leaks=0",UBSAN_OPTIONS="halt_on_error=1")
    for mode in ["normal","reject","delay","nil","allow-saved","deny-saved","fail","legacy","zero-flow","zero-fail","previous-version","notifications","notifications-concurrent","notifications-legacy","notifications-v1","notifications-fail"]:
        subprocess.run([str(binary),mode],check=True,env=env,timeout=30)
    header=temporary/"Bridge.h"
    header.write_text('#import <Foundation/Foundation.h>\nvoid AdvertisingSwiftSetup(void);\nNSUUID * _Nonnull AdvertisingFixtureUUID(void);\n')
    swift=temporary/"main.swift"
    swift.write_text('import Foundation\nAdvertisingSwiftSetup()\nlet value = AdvertisingFixtureUUID() as UUID\nprecondition(value.uuidString == "22222222-2222-4222-8222-222222222222")\nprecondition(value == UUID(uuidString: "22222222-2222-4222-8222-222222222222")!)\nprint("advertising Swift UUID bridge: passed")\n')
    subprocess.run(["xcrun","clang","-fobjc-arc","-fblocks","-Dmain=AdvertisingFixtureMain","-I",str(root/"src/Shadow.framework/Headers"),"-c",str(test),"-o",str(temporary/"fixture.o")],check=True)
    subprocess.run(["xcrun","swiftc","-import-objc-header",str(header),str(swift),str(temporary/"fixture.o"),"-o",str(temporary/"swift-check")],check=True)
    subprocess.run([str(temporary/"swift-check")],check=True,timeout=30)
