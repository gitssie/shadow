#import <Foundation/Foundation.h>
static inline BOOL SHDWFingerprintAdvertisingUUIDValid(id value) {
    if (![value isKindOfClass:NSString.class]) return NO;
    NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:value];
    return uuid && ![uuid.UUIDString isEqual:@"00000000-0000-0000-0000-000000000000"];
}
static inline BOOL SHDWFingerprintAdvertisingTrackingStatus(NSString *mode, NSUInteger authorization, NSUInteger *status) {
    if ([mode isEqual:@"perApp"]) { if (status) *status = authorization == 2 || authorization == 3 ? authorization : 0; return YES; }
    if ([mode isEqual:@"zero"]) { if (status) *status = authorization == 2 ? 2 : 0; return YES; }
    return NO;
}
static inline NSString *SHDWFingerprintAdvertisingValue(NSString *mode, id saved, NSString *native, NSUInteger authorization) {
    if ([mode isEqual:@"zero"]) return @"00000000-0000-0000-0000-000000000000";
    if ([mode isEqual:@"perApp"]) {
        if (authorization == 3 && SHDWFingerprintAdvertisingUUIDValid(saved)) return [[NSUUID alloc] initWithUUIDString:saved].UUIDString;
        return @"00000000-0000-0000-0000-000000000000";
    }
    return native;
}
