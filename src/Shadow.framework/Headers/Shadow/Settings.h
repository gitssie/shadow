#ifndef shadow_settings_h
#define shadow_settings_h

#import <Foundation/Foundation.h>
#define SHDW_SYSTEM_PREFERENCES_KEY @"BackupSystemPreferencesEnabled"

__attribute__((visibility("default")))
@interface ShadowSettings : NSObject
@property(strong, nonatomic, readonly)
    NSDictionary<NSString *, id> *defaultSettings;
@property(strong, nonatomic, readonly) NSUserDefaults *userDefaults;

+ (instancetype)sharedInstance;
- (BOOL)isValidFingerprintData:(NSDictionary *)data;
+ (BOOL)isValidFingerprintData:(NSDictionary *)data;

- (NSDictionary<NSString *, id> *)getPreferencesForIdentifier:
    (NSString *)bundleIdentifier;
- (NSDictionary *)fingerprintDataForIdentifier:(NSString *)bundleIdentifier;
- (NSString *)fingerprintOwnerIdentifierForIdentifier:(NSString *)bundleIdentifier;
- (NSUUID *)storedFingerprintVendorIdentifierForIdentifier:(NSString *)bundleIdentifier;
- (NSDictionary *)runtimeFingerprintDataForIdentifier:(NSString *)bundleIdentifier;
- (NSDictionary *)runtimeFingerprintDataForIdentifier:(NSString *)bundleIdentifier
                                   vendorIdentifier:(NSUUID *__autoreleasing *)vendorIdentifier;
- (BOOL)refreshFingerprintDataForIdentifier:(NSString *)bundleIdentifier;
- (BOOL)refreshFingerprintDataForIdentifier:(NSString *)bundleIdentifier
                            lockOnSuccess:(BOOL)lockOnSuccess;
- (BOOL)refreshFingerprintDataForIdentifier:(NSString *)bundleIdentifier
                            lockOnSuccess:(BOOL)lockOnSuccess
                        replaceBackedData:(BOOL)replaceBackedData;
- (void)reset;
@end
#endif
