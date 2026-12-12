"""Exercise production advertising selection and configuration validation."""
from pathlib import Path
import subprocess, sys, tempfile
if sys.platform != "darwin":
    print("SKIP: macOS Foundation required")
    raise SystemExit(0)
root=Path(__file__).resolve().parents[1]
source=r'''
#import <Shadow/FingerprintAdvertising.h>
#import <Shadow/FingerprintConfiguration.h>
#include <assert.h>
int main(void){@autoreleasepool{
NSString *native=@"11111111-1111-4111-8111-111111111111",*saved=@"22222222-2222-4222-8222-222222222222",*zero=@"00000000-0000-0000-0000-000000000000";
for(NSString *mode in @[@"system",@"zero",@"perApp"]){
 NSMutableDictionary *config=[SHDWFingerprintConfiguration.defaultConfiguration mutableCopy];config[@"Advertising"]=@{@"Mode":mode};assert([SHDWFingerprintConfiguration configurationByValidating:config error:NULL]);
}
assert([SHDWFingerprintConfiguration.defaultConfiguration[@"Advertising"][@"Mode"] isEqual:@"zero"]);
assert([SHDWFingerprintAdvertisingValue(@"perApp",saved,native,3) isEqual:saved]);
assert([SHDWFingerprintAdvertisingValue(@"perApp",saved,zero,3) isEqual:saved]);
for(NSUInteger state=0;state<3;state++)assert([SHDWFingerprintAdvertisingValue(@"perApp",saved,native,state)isEqual:zero]);
assert([SHDWFingerprintAdvertisingValue(@"zero",saved,native,3) isEqual:zero]);
assert([SHDWFingerprintAdvertisingValue(@"system",saved,native,0) isEqual:native]);
assert(SHDWFingerprintAdvertisingValue(@"system",saved,nil,0)==nil);
for(id invalid in @[@42,@"bad",zero,NSNull.null]){
 assert(!SHDWFingerprintAdvertisingUUIDValid(invalid));
 assert([SHDWFingerprintAdvertisingValue(@"perApp",invalid,native,3) isEqual:zero]);
}
assert([SHDWFingerprintAdvertisingValue(@"perApp",nil,native,3) isEqual:zero]);
NSUInteger status=99;
for(NSUInteger state=0;state<4;state++)assert(SHDWFingerprintAdvertisingTrackingStatus(@"perApp",state,&status)&&status==(state==2||state==3?state:0));
for(NSUInteger state=0;state<4;state++)assert(SHDWFingerprintAdvertisingTrackingStatus(@"zero",state,&status)&&status==(state==2?2:0));
assert(SHDWFingerprintAdvertisingTrackingStatus(@"zero",2,&status) && status==2);
assert(!SHDWFingerprintAdvertisingTrackingStatus(@"system",0,&status) && status==2);
assert(SHDWFingerprintAdvertisingTrackingStatus(@"perApp",0,NULL));
NSMutableDictionary *legacy=[SHDWFingerprintConfiguration.defaultConfiguration mutableCopy];[legacy removeObjectForKey:@"Advertising"];assert([SHDWFingerprintConfiguration configurationByValidating:legacy error:NULL]);
for(id invalid in @[@{@"Mode":@"bad"},@{@"Mode":@"perApp",@"extra":@1},NSNull.null,@[]]){legacy[@"Advertising"]=invalid;assert(![SHDWFingerprintConfiguration configurationByValidating:legacy error:NULL]);}
puts("PASS: zero default, configuration-derived ATT and zero/system/perApp, absent/invalid saved ID, legacy and strict mode validation");
}return 0;}
'''
with tempfile.TemporaryDirectory(prefix="shadow-advertising-test-") as d:
    p=Path(d); (p/"fixture.m").write_text(source)
    subprocess.run(["xcrun","clang","-fobjc-arc","-fblocks","-Wall","-Wextra","-Werror","-fsanitize=address,undefined","-framework","Foundation","-I",str(root/"src/Shadow.framework/Headers"),str(p/"fixture.m"),str(root/"src/Shadow.framework/Fingerprint/Configuration.m"),"-o",str(p/"fixture")],check=True)
    subprocess.run([str(p/"fixture")],check=True)
