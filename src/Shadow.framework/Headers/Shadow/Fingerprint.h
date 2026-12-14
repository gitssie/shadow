#ifndef shadow_fingerprint_h
#define shadow_fingerprint_h

#import <Foundation/Foundation.h>
#import <Shadow/FingerprintLock.h>

NS_ASSUME_NONNULL_BEGIN

// One saved application record for a single UI refresh.
@interface SHDWFingerprintSnapshot : NSObject
@property(nonatomic, readonly, copy) NSDictionary *configuration;
@property(nonatomic, readonly, copy, nullable) NSDictionary *profile;
@property(nonatomic, readonly, nullable) NSString *displayIdentifier;
@property(nonatomic, readonly) BOOL locked;
@property(nonatomic, readonly) BOOL enabled;
- (instancetype)init NS_UNAVAILABLE;
@end

__attribute__((visibility("default")))
@interface SHDWFingerprintStore : NSObject
+ (instancetype)sharedStore;
+ (nullable NSString *)deviceFingerprintForData:(NSDictionary *)data;
- (NSArray<NSString *> *)registeredBundleIdentifiers;
- (SHDWFingerprintSnapshot *)snapshotForApplication:(NSString *)bundleID;
// Reads a saved snapshot without generating or repairing a profile.
- (nullable NSDictionary *)profileForBundleIdentifier:(NSString *)bundleID;
// Registers a selection; fingerprint generation requires refreshApplication:.
- (BOOL)registerApplication:(NSString *)bundleID error:(NSError * _Nullable * _Nullable)error;
// Saves the new profile and its locked state together.
- (BOOL)refreshApplication:(NSString *)bundleID error:(NSError * _Nullable * _Nullable)error;
// Used by explicit cleanup/reset flows that create a new environment.
- (BOOL)refreshApplication:(NSString *)bundleID replaceBackedData:(BOOL)replaceBackedData error:(NSError * _Nullable * _Nullable)error;
// Samples the saved GPS anchor before a cleanup/reset mutates state.
- (nullable NSDictionary *)prepareGPSForApplication:(NSString *)bundleID error:(NSError * _Nullable * _Nullable)error;
// Commits the generation with the GPS result of the same pending operation.
- (BOOL)refreshApplication:(NSString *)bundleID replaceBackedData:(BOOL)replaceBackedData preparedGPS:(NSDictionary *)gps error:(NSError * _Nullable * _Nullable)error;
- (BOOL)removeApplication:(NSString *)bundleID error:(NSError * _Nullable * _Nullable)error;
- (NSDictionary *)configurationForApplication:(NSString *)bundleID;
- (BOOL)setConfiguration:(NSDictionary *)configuration forApplication:(NSString *)bundleID error:(NSError * _Nullable * _Nullable)error;
// Enabling without a saved anchor may look up the public IP. Call on a worker.
- (BOOL)setGPSEnabled:(BOOL)enabled forApplication:(NSString *)bundleID error:(NSError * _Nullable * _Nullable)error;
// Replaces only the saved GPS anchor and sample. Call on a worker.
- (BOOL)refreshGPSForApplication:(NSString *)bundleID error:(NSError * _Nullable * _Nullable)error;
- (BOOL)enabledForApplication:(NSString *)bundleID;
- (BOOL)setEnabled:(BOOL)value forApplication:(NSString *)bundleID error:(NSError * _Nullable * _Nullable)error;
- (BOOL)lockedForApplication:(NSString *)bundleID;
- (BOOL)setLocked:(BOOL)value forApplication:(NSString *)bundleID error:(NSError * _Nullable * _Nullable)error;
- (BOOL)shadowEnabledForApplication:(NSString *)bundleID;
- (BOOL)setShadowEnabled:(BOOL)value forApplication:(NSString *)bundleID error:(NSError * _Nullable * _Nullable)error;
- (BOOL)aggressiveForApplication:(NSString *)bundleID;
- (BOOL)setAggressive:(BOOL)value forApplication:(NSString *)bundleID error:(NSError * _Nullable * _Nullable)error;
// Full stable fingerprint for the supported seven-input SHA256 tree.
- (nullable NSString *)deviceFingerprintForApplication:(NSString *)bundleID;
@end

NS_ASSUME_NONNULL_END
#endif
