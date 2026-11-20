#ifndef shadow_fingerprint_settings_refresh_h
#define shadow_fingerprint_settings_refresh_h

#import <Shadow/Settings.h>

@interface ShadowSettings (FingerprintRefresh)
- (BOOL)refreshFingerprintDataForIdentifier:(NSString *)bundleIdentifier
                            lockOnSuccess:(BOOL)lockOnSuccess
                        replaceBackedData:(BOOL)replaceBackedData
                              preparedGPS:(NSDictionary *)gps;
@end

#endif
