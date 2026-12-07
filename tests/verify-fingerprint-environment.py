"""Execute production environment hooks with native Objective-C runtime fixtures."""
from pathlib import Path
import subprocess
import hashlib
import hmac
import sys
import tempfile

if sys.platform != "darwin":
    raise SystemExit("This optional check requires macOS Foundation")

root = Path(__file__).resolve().parents[1]
environment = (root / "src/ShadowCore.dylib/hooks/Universal/FingerprintEnvironment.x").read_text()


def body(source, signature):
    start = source.index(signature)
    end = source.index("{", start) + 1
    depth = 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[start:end]


integration = (root / "src/ShadowCore.dylib/hooks/Universal/Fingerprint.x").read_text()
prepare_integration = body(integration, "void shdw_universal_fingerprint_prepare(")
assert prepare_integration.index("if(!shdw_fingerprint_enabled)") < prepare_integration.index(
    "shdw_universal_fingerprint_environment_prepare(hooks)")
dyld = (root / "src/ShadowCore.dylib/hooks/Universal/dyld.x").read_text()
for signature in ("static void* shdw_dlopen_completed(",
                  "void shdw_universal_dyld_updatelibs(", "static void shdw_bulk_load_handler("):
    callback = body(dyld, signature)
    retry = callback.index("shdw_universal_fingerprint_environment_")
    if "shdw_detector_present" in callback:
        assert retry < callback.index("shdw_detector_present")


production = environment[environment.index("static unsigned"):]
production = production.replace("backtrace(", "test_backtrace(").replace("dladdr(", "test_dladdr(")
production = production.replace('objc_getClass("UIScreen")', 'fixture_get_class("FixtureScreen")')
production = production.replace('objc_getClass("UIDevice")', 'fixture_get_class("FixtureDevice")')
production = production.replace("[UIDevice currentDevice]", "fixture_device()")
production = production.replace("UIDevice *device", "id device")
production = production.replace("object_getClass(NSProcessInfo.processInfo)", 'fixture_get_class("FixtureProcessInfo")')
assert "%hook" not in environment and "%init" not in environment
assert "[hooks hookMessageInClass:cls withSelector:selector" in environment

source = r'''
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#import "FingerprintEnvironment.h"
#import <Shadow/FingerprintBattery.h>
#include <assert.h>
#include <math.h>
#include <stdlib.h>
#include <pthread.h>
typedef NS_ENUM(NSInteger, UIDeviceBatteryState) {
    UIDeviceBatteryStateUnknown, UIDeviceBatteryStateUnplugged,
    UIDeviceBatteryStateCharging, UIDeviceBatteryStateFull
};
@interface SHDWHookSession : NSObject
- (BOOL)hookMessageInClass:(Class)cls withSelector:(SEL)selector
    withReplacement:(void *)replacement outOldPtr:(void **)original;
@end
static BOOL enabled, appCaller=YES;
static BOOL appMainFrame;
static int test_backtrace(void **frames, int capacity) {
    assert(capacity > 0); frames[0]=(void *)2; return 1;
}
static int test_dladdr(const void *address, Dl_info *info) {
    assert(address==(void *)2);
    info->dli_sname=appMainFrame ? "UIApplicationMain" : "initializer";
    info->dli_fname="/System/Library/PrivateFrameworks/UIKitCore.framework/UIKitCore";
    return 1;
}
static unsigned internalDepth, installations, nativeCalls;
static const void *fakeCaller=(void *)1;
static NSDictionary *profile;
static unsigned profileReads;
static void leave_internal(BOOL *active) { (void)active;internalDepth--; }
#define SHADOW_INTERNAL_SCOPE for(BOOL active __attribute__((cleanup(leave_internal)))=(internalDepth++,YES);active;active=NO)
static NSDictionary *SHDWFingerprintData(NSString *bundle) {
    (void)bundle; assert(internalDepth);profileReads++;return profile;
}
#define __builtin_return_address(n) fakeCaller
#define __builtin_extract_return_addr(c) (c)
static BOOL shdw_fingerprint_is_enabled(void) { return enabled; }
static BOOL shdw_fingerprint_app_caller(const void *caller) {
    assert(caller==fakeCaller);
    return enabled && appCaller && !internalDepth;
}
static SHDWHookSession *currentSession;
static SHDWHookSession *SHDWHookSessionSetCurrent(SHDWHookSession *session) {
    SHDWHookSession *previous=currentSession; currentSession=session; return previous;
}
static CGFloat nativeBrightness=0.60;
static CGFloat value_brightness(id self,SEL cmd) {
    (void)self;(void)cmd;__atomic_fetch_add(&nativeCalls,1,__ATOMIC_RELAXED);return nativeBrightness;
}
static float nativeBattery=0.60f;
static BOOL monitoring;
@interface NSObject (FixtureMonitoring)
- (void)setBatteryMonitoringEnabled:(BOOL)value;
@end
@implementation NSObject (FixtureMonitoring)
- (void)setBatteryMonitoringEnabled:(BOOL)value { monitoring=value; }
@end
static id fixture_device(void) { return [objc_getClass("FixtureDevice") new]; }
static float value_batteryLevel(id self,SEL cmd) {
    (void)self;(void)cmd;__atomic_fetch_add(&nativeCalls,1,__ATOMIC_RELAXED);
    return monitoring ? nativeBattery : -1.0f;
}
static UIDeviceBatteryState nativeState=UIDeviceBatteryStateFull;
static UIDeviceBatteryState value_batteryState(id self,SEL cmd) {
    (void)self;(void)cmd;__atomic_fetch_add(&nativeCalls,1,__ATOMIC_RELAXED);return nativeState;
}
static BOOL value_isLowPowerModeEnabled(id self,SEL cmd) { (void)self;(void)cmd; nativeCalls++;return YES; }
static NSProcessInfoThermalState value_thermalState(id self,SEL cmd) { (void)self;(void)cmd; nativeCalls++;return NSProcessInfoThermalStateCritical; }
static Class register_class(const char *name) {
    Class cls=objc_allocateClassPair(NSObject.class,name,0);assert(cls);
    objc_registerClassPair(cls);return cls;
}
static void add_getter(Class cls,SEL selector,IMP implementation,const char *resultType) {
    char encoding[16];snprintf(encoding,sizeof encoding,"%s@:",resultType);
    assert(class_addMethod(cls,selector,implementation,encoding));
}
static SEL failSelector, retainedFailSelector;
static unsigned failuresRemaining, refused, registryWrites, attempts;
static dispatch_block_t pendingBlock;
static unsigned enqueues, classLookups;
static BOOL delivering, directInstallation, loadScreenOnInstall;
static Class lateScreenClass;
void shdw_universal_fingerprint_environment_prepare(SHDWHookSession *hooks);
static void test_dispatch_async(dispatch_queue_t queue,dispatch_block_t block) {
    assert(queue==dispatch_get_main_queue() && !pendingBlock);
    pendingBlock=[block copy];enqueues++;
}
#define dispatch_async test_dispatch_async
static void deliver_pending(void) {
    assert(pendingBlock && !delivering);
    dispatch_block_t block=pendingBlock;pendingBlock=nil;
    delivering=YES;block();delivering=NO;
}
static Class fixture_get_class(const char *name) {
    assert(delivering || directInstallation);classLookups++;return objc_getClass(name);
}
@implementation SHDWHookSession
- (BOOL)hookMessageInClass:(Class)cls withSelector:(SEL)selector
    withReplacement:(void *)replacement outOldPtr:(void **)original {
    assert(currentSession==self && original && !*original);
    assert(delivering || directInstallation);
    if(loadScreenOnInstall && selector==@selector(isLowPowerModeEnabled)) {
        unsigned queued=enqueues;
        lateScreenClass=register_class("FixtureScreen");
        add_getter(lateScreenClass,@selector(brightness),(IMP)value_brightness,@encode(CGFloat));
        loadScreenOnInstall=NO;
        shdw_universal_fingerprint_environment_prepare(self);
        shdw_universal_fingerprint_environment_prepare(self);
        assert(enqueues==queued && installations==0);
    }
    attempts++;
    if(selector==failSelector && failuresRemaining) {failuresRemaining--;refused++;return NO;}
    Method method=class_getInstanceMethod(cls,selector);assert(method);
    *original=(void *)method_getImplementation(method);
    if(selector==retainedFailSelector) return NO;
    class_replaceMethod(cls,selector,(IMP)replacement,method_getTypeEncoding(method));
    registryWrites++;installations++;return YES;
}
@end
''' + production + r'''
static CGFloat brightness(id object) {return ((CGFloat(*)(id,SEL))objc_msgSend)(object,@selector(brightness));}
static float battery(id object) {return ((float(*)(id,SEL))objc_msgSend)(object,@selector(batteryLevel));}
static NSInteger state(id object) {return ((NSInteger(*)(id,SEL))objc_msgSend)(object,@selector(batteryState));}
static BOOL lowPower(id object) {return ((BOOL(*)(id,SEL))objc_msgSend)(object,@selector(isLowPowerModeEnabled));}
static NSInteger thermal(id object) {return ((NSInteger(*)(id,SEL))objc_msgSend)(object,@selector(thermalState));}
static void verify_native(id screen,id device,id process) {
    unsigned before=nativeCalls;
    assert(brightness(screen)==nativeBrightness);
    assert(battery(device)==nativeBattery && state(device)==nativeState);
    assert(lowPower(process)==YES && thermal(process)==NSProcessInfoThermalStateCritical);
    assert(nativeCalls==before+5);
}
int main(int argc,char **argv) {@autoreleasepool {
    assert(argc==3 || argc==4);
    unsigned char seed[32];for(unsigned i=0;i<32;i++)seed[i]=(unsigned char)i;
    seed[0]=(unsigned char)strtoul(argv[1],NULL,10);
    NSData *seedData=[NSData dataWithBytes:seed length:sizeof(seed)];
    NSDictionary *legacyProfile=@{@"InterfaceSeed":seedData};
    double fallback=SHDWFingerprintBatteryCoefficientForData(legacyProfile);
    assert(isfinite(fallback) && fallback>=-0.6 && fallback<=0.6);
    for(id invalid in @[@"0.4",NSNull.null,@YES,@NO,@(-0.600001),@0.600001,@(-0.8),@0.8,@(NAN),@(INFINITY)]) {
        assert(SHDWFingerprintBatteryCoefficientForData(@{@"InterfaceSeed":seedData,
            @"BatteryCurveCoefficient":invalid})==fallback);
    }
    for(NSNumber *valid in @[@(-0.6),@0,@0.4,@0.6]) {
        assert(SHDWFingerprintBatteryCoefficientForData(@{@"InterfaceSeed":seedData,
            @"BatteryCurveCoefficient":valid})==valid.doubleValue);
    }
    assert(SHDWFingerprintBatteryCoefficientForData(nil)==0);
    assert(SHDWFingerprintBatteryCoefficientForData(@"bad")==0);
    assert(SHDWFingerprintBatteryCoefficientForData(@{})==0);
    assert(SHDWFingerprintBatteryCoefficientForData(@{@"InterfaceSeed":@"bad"})==0);
    assert(SHDWFingerprintBatteryCoefficientForSeed([NSData data])==0);
    assert(SHDWFingerprintBatteryCoefficientForData(@{@"BatteryCurveCoefficient":@0.4})==0.4);
    BOOL unknown=!strcmp(argv[2],"unknown");
    profile=!strcmp(argv[2],"legacy") ? @{@"InterfaceSeed":seedData} :
        @{@"InterfaceSeed":seedData,@"BatteryCurveCoefficient":@(unknown ? 0 : strtod(argv[2],NULL))};
    double coefficient=SHDWFingerprintBatteryCoefficientForData(profile);
    if(unknown) {
        nativeBattery=-1;
        profile=@{@"BatteryCurveCoefficient":@0};
    }
    if(argc==4) {
        Class screenClass=register_class("FixtureScreen");
        add_getter(screenClass,@selector(brightness),(IMP)value_brightness,@encode(CGFloat));
        id screen=[screenClass new];
        SHDWHookSession *session=[SHDWHookSession new];
        enabled=YES;
        shdw_universal_fingerprint_environment_prepare(session);
        assert(pendingBlock && installations==0);
        directInstallation=YES;
        shdw_universal_fingerprint_environment_dlopen_completed(session);
        assert(installations==0 && pendingBlock);
        appMainFrame=YES;
        shdw_universal_fingerprint_environment_dlopen_completed(session);
        directInstallation=NO;
        CGFloat expected=brightness(screen);
        assert(profileReads==1);
        deliver_pending();
        for(unsigned i=0;i<100;i++) assert(brightness(screen)==expected);
        assert(profileReads==1 && installations==1);
        return 0;
    }
    for(unsigned percent=85;percent<=115;percent++) {
        double scale=percent/100.0;
        double previous=-1;
        for(unsigned now=0;now<=1000;now++) {
            double real=now/1000.0;
            double actual=SHDWFingerprintBrightness(real,scale);
            assert(actual>=previous && actual>=0 && actual<=1);
            assert(fabs(actual-real)<=0.15*real+1e-12);
            previous=actual;
        }
    }
    assert(SHDWFingerprintBrightness(0.0,1.15)==0.0);
    assert(fabs(SHDWFingerprintBrightness(0.50,0.85)-0.425)<1e-12);
    assert(fabs(SHDWFingerprintBrightness(0.50,1.15)-0.575)<1e-12);
    assert(SHDWFingerprintBrightness(0.90,1.15)==1.0);
    assert(isnan(SHDWFingerprintBrightness(NAN,1.15)));
    for(int step=-6;step<=6;step++) {
        double k=step/10.0;
        SHDWFingerprintBattery tracking={0};
        float previous=-1;
        for(unsigned now=0;now<=1000;now++) {
            float real=now/1000.0f;
            double reference=(double)real+k*real*(1.0-real);
            float actual=SHDWFingerprintBatteryUpdate(&tracking,k,real);
            assert(fabs(actual-reference)<1e-6 && actual>=0 && actual<=1);
            assert(fabs(actual-real)<=0.150001 && actual>previous);
            if(now==0 || now==1000) assert(actual==real);
            else assert(actual>0 && actual<1);
            previous=actual;
        }
    }
    SHDWFingerprintBattery delayed={0};
    assert(SHDWFingerprintBatteryUpdate(&delayed,0.4,-1)==-1 && !delayed.hasLevel);
    assert(SHDWFingerprintBatteryUpdate(&delayed,0.4,NAN)==-1 && !delayed.hasLevel);
    assert(fabsf(SHDWFingerprintBatteryUpdate(&delayed,0.4,0.50f)-0.60f)<1e-6f);
    assert(SHDWFingerprintBatteryUpdate(&delayed,0.4,-1)==0.60f);
    assert(SHDWFingerprintBatteryUpdate(&delayed,0.4,INFINITY)==0.60f);
    assert(SHDWFingerprintBatteryUpdate(&delayed,-0.6,0.50f)==0.35f);
    assert(SHDWFingerprintBatteryUpdate(&delayed,0.6,0.50f)==0.65f);
    assert(SHDWFingerprintBatteryUpdate(&delayed,-5.0/12.0,0.40f)==0.30f);
    for(NSNumber *invalid in @[@(-0.600001),@0.600001,@(-0.8),@0.8,@(NAN),@(INFINITY)])
        assert(SHDWFingerprintBatteryUpdate(&delayed,invalid.doubleValue,0.50f)==0.50f);
    assert(SHDWFingerprintBatteryUpdate(&delayed,0,0.29f)<0.30f);
    assert(!(SHDWFingerprintBatteryUpdate(&delayed,0,0.30f)<0.30f));
    Class processBase=register_class("FixtureProcessInfoBase");
    Class processClass=objc_allocateClassPair(processBase,"FixtureProcessInfo",0);assert(processClass);
    objc_registerClassPair(processClass);
    add_getter(processBase,@selector(isLowPowerModeEnabled),(IMP)value_isLowPowerModeEnabled,@encode(BOOL));
    SHDWHookSession *session=[SHDWHookSession new],*previous=[SHDWHookSession new];currentSession=previous;
    shdw_universal_fingerprint_environment_prepare(session);
    assert(installations==0 && currentSession==previous && !pendingBlock && !enqueues);
    enabled=YES;
    shdw_universal_fingerprint_environment_prepare(nil);assert(installations==0 && !pendingBlock);
    shdw_universal_fingerprint_environment_prepare(session);
    assert(installations==0 && pendingBlock && enqueues==1 && classLookups==0);
    shdw_universal_fingerprint_environment_prepare(session);
    assert(installations==0 && enqueues==1 && classLookups==0);
    enabled=NO;deliver_pending();
    assert(installations==0 && shdw_environment_scheduled==0 && classLookups==0);
    enabled=YES;
    shdw_universal_fingerprint_environment_prepare(session);
    assert(installations==0 && enqueues==2 && classLookups==0);
    loadScreenOnInstall=YES;
    deliver_pending();
    assert(installations==1 && currentSession==previous && pendingBlock && shdw_environment_scheduled==1);
    assert(lateScreenClass && shdw_environment_brightness_state==0 && !shdw_environment_native_brightness);
    unsigned afterDirtyPass=enqueues;
    deliver_pending();
    assert(installations==2 && !pendingBlock && shdw_environment_scheduled==0 && enqueues==afterDirtyPass);
    assert(shdw_environment_brightness_state==2 && shdw_environment_requested==0);
    add_getter(processBase,@selector(thermalState),(IMP)value_thermalState,@encode(NSProcessInfoThermalState));
    Class screenClass=lateScreenClass,deviceClass=register_class("FixtureDevice");
    add_getter(deviceClass,@selector(batteryLevel),(IMP)value_batteryLevel,@encode(float));
    failSelector=@selector(batteryLevel);failuresRemaining=1;
    shdw_universal_fingerprint_environment_prepare(session);
    assert(installations==2 && pendingBlock);
    deliver_pending();assert(installations==3 && refused==1 && !pendingBlock && shdw_environment_scheduled==0);
    assert(shdw_environment_brightness_state==2 && shdw_environment_native_brightness);
    assert(shdw_environment_batteryLevel_state==0 && !shdw_environment_native_batteryLevel);
    assert(shdw_environment_batteryState_state==0);
    add_getter(deviceClass,@selector(batteryState),(IMP)value_batteryState,@encode(UIDeviceBatteryState));
    shdw_universal_fingerprint_environment_prepare(session);assert(installations==3 && pendingBlock);
    deliver_pending();assert(installations==5 && !pendingBlock && shdw_environment_scheduled==0);
    unsigned completeEnqueues=enqueues;
    shdw_universal_fingerprint_environment_prepare(session);
    assert(installations==5 && currentSession==previous && !pendingBlock && enqueues==completeEnqueues);
    assert(registryWrites==5 && monitoring && profileReads==1);
    assert(shdw_environment_brightness_state==2 && shdw_environment_batteryLevel_state==2);
    assert(shdw_environment_batteryState_state==2 && shdw_environment_isLowPowerModeEnabled_state==2);
    assert(shdw_environment_thermalState_state==2);
    Class failureClass=register_class("FixtureRetainedFailure");
    retainedFailSelector=NSSelectorFromString(@"retainedFailure");
    add_getter(failureClass,retainedFailSelector,(IMP)value_isLowPowerModeEnabled,@encode(BOOL));
    IMP failedOriginal=NULL;
    unsigned failedState=0,beforeAttempts=attempts;
    SHDWHookSessionSetCurrent(session);directInstallation=YES;
    shdw_environment_install(session,failureClass,retainedFailSelector,@encode(BOOL),
        (IMP)shdw_environment_isLowPowerModeEnabled,&failedOriginal,&failedState);
    assert(failedState==3 && failedOriginal==(IMP)value_isLowPowerModeEnabled);
    assert(attempts==beforeAttempts+1 && registryWrites==5 && installations==5);
    assert(class_getMethodImplementation(failureClass,retainedFailSelector)==failedOriginal);
    shdw_environment_install(session,failureClass,retainedFailSelector,@encode(BOOL),
        (IMP)shdw_environment_isLowPowerModeEnabled,&failedOriginal,&failedState);
    assert(failedState==3 && attempts==beforeAttempts+1 && registryWrites==5);
    SHDWHookSessionSetCurrent(previous);directInstallation=NO;
    id base=[processBase new];
    assert(((BOOL(*)(id,SEL))objc_msgSend)(base,@selector(isLowPowerModeEnabled))==YES);
    assert(((NSInteger(*)(id,SEL))objc_msgSend)(base,@selector(thermalState))==NSProcessInfoThermalStateCritical);
    nativeCalls=0;
    assert(!shdw_environment_has_getter(screenClass,@selector(brightness),@encode(float)));
    id screen=[screenClass new],device=[deviceClass new],process=[processClass new];
    CGFloat initialBrightness=brightness(screen);
    double brightnessScale=initialBrightness/nativeBrightness;
    nativeBrightness=0.30;
    CGFloat expectedBrightness=(CGFloat)(nativeBrightness*brightnessScale);
    assert(fabs(brightness(screen)-expectedBrightness)<1e-12 && expectedBrightness<initialBrightness);
    nativeBrightness=0.0;
    assert(brightness(screen)==0.0);
    nativeBrightness=1.0;
    assert(fabs(brightness(screen)-fmin(brightnessScale,1.0))<1e-12);
    nativeBrightness=0.30;
    if(unknown) {
        assert(battery(device)==-1 && lowPower(process)==YES);
    }
    nativeBattery=0.65f;
    float startupLevel=(float)(0.65+coefficient*0.65*0.35);
    assert(fabsf(battery(device)-startupLevel)<1e-6f);
    assert(state(device)==nativeState);
    assert(lowPower(process)==(startupLevel<0.30f));
    // A running process pins its coefficient even if the source later changes.
    profile=@{@"BatteryCurveCoefficient":@0.123};
    nativeBattery=0.60f;
    float initialLevel=(float)(0.60+coefficient*0.60*0.40);
    nativeCalls=0;
    dispatch_apply(256,dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT,0),^(size_t index){
        (void)index;
        @autoreleasepool {
            assert(fabs(brightness(screen)-expectedBrightness)<1e-12);
            assert(fabsf(battery(device)-initialLevel)<1e-6f);
            assert(state(device)==nativeState);
            assert(lowPower(process)==(initialLevel<0.30f));
            assert(thermal(process)==NSProcessInfoThermalStateNominal);
        }
    });
    assert(nativeCalls==256*4 && profileReads==2);
    const float readings[]={0.65f,0.55f,0.30f,0.29f,0.50f,0.0f,1.0f,0.65f,-1.0f,NAN,INFINITY,0.60f};
    float last=0.60f;
    for(unsigned i=0;i<sizeof(readings)/sizeof(readings[0]);i++) {
        nativeBattery=readings[i];
        if(nativeBattery>=0 && nativeBattery<=1) last=nativeBattery;
        double reference=(double)last+coefficient*last*(1.0-last);
        float level=(float)(round(reference*1000000.0)/1000000.0);
        for(unsigned repeat=0;repeat<10;repeat++) {
            assert(fabsf(battery(device)-level)<1e-6f);
            assert(lowPower(process)==(level<0.30f));
            for(NSInteger value=UIDeviceBatteryStateUnknown;value<=UIDeviceBatteryStateFull;value++) {
                nativeState=(UIDeviceBatteryState)value;
                assert(state(device)==value);
            }
        }
    }
    nativeBattery=0.60f;
    appCaller=NO;verify_native(screen,device,process);appCaller=YES;
    internalDepth=1;verify_native(screen,device,process);internalDepth=0;
    enabled=NO;verify_native(screen,device,process);enabled=YES;
    assert(profileReads==2);
    printf("%.17g %.17g\n",(double)initialBrightness,coefficient);
}}
'''

with tempfile.TemporaryDirectory(prefix="shadow-environment-") as tmp:
    src = Path(tmp) / "test.m"
    binary = Path(tmp) / "test"
    src.write_text(source)
    subprocess.run([
        "xcrun", "clang", "-fobjc-arc", "-fblocks", "-Wall", "-Wextra", "-Werror",
        "-fsanitize=address,undefined", "-framework", "Foundation",
        "-I", str(root / "src/Shadow.framework/Headers"),
        "-I", str(root / "src/ShadowCore.dylib/policy"), str(src), "-o", str(binary),
    ], check=True)
    for seed_byte, saved in [(0, "-0.6"), (33, "0.6"), (0, "-0.8"), (34, "0.8"),
                             (72, "0"), (73, "0.4"), (255, "legacy"), (0, "unknown")]:
        args = [str(binary), str(seed_byte), saved]
        result = subprocess.check_output(args, text=True).split()
        seed = bytes([seed_byte, *range(1, 32)])
        brightness_digest = hmac.new(seed, b"shadow.brightness-curve.v1", hashlib.sha256).digest()
        brightness_scale = 0.85 + int.from_bytes(brightness_digest[:4], "big") / 0xFFFFFFFF * 0.30
        brightness = 0.60 if saved == "unknown" else 0.60 * brightness_scale
        if saved == "unknown":
            coefficient = 0
        elif saved == "legacy" or abs(float(saved)) > 0.6:
            legacy_digest = hmac.new(seed, b"shadow.battery-curve.v1", hashlib.sha256).digest()
            coefficient = int.from_bytes(legacy_digest[:4], "big") / 0xFFFFFFFF * 1.2 - 0.6
        else:
            coefficient = float(saved)
        assert abs(float(result[0]) - brightness) < 1e-12
        assert abs(float(result[1]) - coefficient) < 1e-15
        assert subprocess.check_output(args, text=True).split() == result
        subprocess.run(args + ["completion"], check=True)

print("fingerprint environment: live brightness with 15% relative deviation and clamping, stable seed across launches, battery curve, low-power threshold, charging state, concurrent reads, unavailable readings, native scope and installation lifecycle passed")
