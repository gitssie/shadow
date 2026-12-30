#import <Foundation/Foundation.h>
#import "Archive.h"
#include <sys/types.h>

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSString *const SHDWAppStateErrorDomain;

// The device adapter owns target authority and shared-group checks. A target
// has bundleID, token, version, build, containers (ID -> path), keychainGroups.
// The main container ID is "data"; other IDs are stable shared-group IDs.
// Capture returns data/configuration/locked; archive identity excludes locked.
// Fingerprint restoration writes data/configuration and locked=YES together.
@protocol SHDWAppStateBackend <NSObject>
- (nullable NSDictionary *)resolveBundle:(NSString *)bundleID error:(NSError **)error;
- (BOOL)stopTarget:(NSDictionary *)target error:(NSError **)error;
- (BOOL)assertStopped:(NSDictionary *)target error:(NSError **)error;
// Keep process/container authority valid throughout the minimum settling interval.
- (BOOL)waitForStoppedTarget:(NSDictionary *)target duration:(NSTimeInterval)duration error:(NSError **)error;
- (BOOL)flushPreferencesForTarget:(NSDictionary *)target error:(NSError **)error;
- (nullable NSString *)currentVendorIdentifierForTarget:(NSDictionary *)target error:(NSError **)error;
- (nullable NSDictionary *)capturePreferencesForTarget:(NSDictionary *)target error:(NSError **)error;
- (BOOL)validatePreferences:(NSDictionary *)preferences target:(NSDictionary *)target error:(NSError **)error;
- (BOOL)restorePreferences:(NSDictionary *)preferences target:(NSDictionary *)target error:(NSError **)error;
- (nullable NSArray<NSDictionary *> *)captureKeychainForTarget:(NSDictionary *)target error:(NSError **)error;
- (BOOL)validateKeychain:(NSArray<NSDictionary *> *)records target:(NSDictionary *)target error:(NSError **)error;
- (BOOL)restoreKeychain:(NSArray<NSDictionary *> *)records target:(NSDictionary *)target error:(NSError **)error;
- (nullable NSDictionary *)captureFingerprintForTarget:(NSDictionary *)target error:(NSError **)error;
- (BOOL)validateFingerprint:(NSDictionary *)fingerprint target:(NSDictionary *)target error:(NSError **)error;
- (BOOL)restoreFingerprint:(NSDictionary *)fingerprint target:(NSDictionary *)target error:(NSError **)error;
@optional
// The primary iCloud account on this device, when available.
- (nullable NSString *)currentICloudAppleID;
// Stop and settle in one continuous quiet window, when supported by the backend.
- (BOOL)stopTarget:(NSDictionary *)target settleFor:(NSTimeInterval)duration error:(NSError **)error;
// Validate an imported Keychain payload against the live records already
// captured in the same stopped-app operation.
- (BOOL)validateKeychain:(NSArray<NSDictionary *> *)records
 againstCapturedKeychain:(NSArray<NSDictionary *> *)current
                  target:(NSDictionary *)target error:(NSError **)error;
@end

@interface SHDWAppStateStore : NSObject
@property(nonatomic, copy, nullable) SHDWStateProgress progressHandler;
// Cooperative caller context, not an authentication credential. Defaults to phone.
@property(nonatomic, copy, nullable) NSString *requester;
@property(nonatomic) BOOL usesDirectoryBackups;
@property(nonatomic, copy, nullable) NSString * _Nullable (^currentIdentityProvider)(NSString *bundleID);
- (nullable NSDictionary *)ownershipBundle:(NSString *)bundleID idfv:(NSString *)idfv error:(NSError **)error;
- (nullable NSDictionary *)claimBundle:(NSString *)bundleID idfv:(NSString *)idfv error:(NSError **)error;
- (nullable NSDictionary *)releaseBundle:(NSString *)bundleID idfv:(NSString *)idfv error:(NSError **)error;
- (nullable instancetype)initWithRoot:(NSString *)root backend:(id<SHDWAppStateBackend>)backend error:(NSError **)error;
// Storage and restored container entries use this UID/GID; SUID/SGID are rejected.
- (nullable instancetype)initWithRoot:(NSString *)root ownerUID:(uid_t)uid ownerGID:(gid_t)gid backend:(id<SHDWAppStateBackend>)backend error:(NSError **)error;
- (nullable instancetype)initWithRoot:(NSString *)root ownerUID:(uid_t)uid ownerGID:(gid_t)gid backend:(id<SHDWAppStateBackend>)backend readOnly:(BOOL)readOnly error:(NSError **)error;
// Each snapshot stores manifest.plist, a data payload, and state.tar.zst. Metadata is title/note.
- (nullable NSDictionary *)backupBundle:(NSString *)bundleID metadata:(nullable NSDictionary *)metadata error:(NSError **)error;
// The caller supplies the native full-reset adapter; storage keeps one exclusive
// lock through identity validation, verified backup publication and reset.
- (nullable NSDictionary *)backupAndResetBundle:(NSString *)bundleID expectedIDFV:(NSString *)idfv
    reset:(NSDictionary * _Nullable (^)(NSDictionary *target, NSError **error))reset error:(NSError **)error;
// Explicitly discards the expected live environment; creates no snapshot.
- (nullable NSDictionary *)discardAndResetBundle:(NSString *)bundleID expectedIDFV:(NSString *)idfv
    reset:(NSDictionary * _Nullable (^)(NSDictionary *target, NSError **error))reset error:(NSError **)error;
// Indexed Manager queries leave snapshot files and their manifests unchanged.
+ (BOOL)validateCatalogQuery:(NSDictionary *)query error:(NSError **)error;
// No page or count. A missing selected snapshot is represented by an empty dictionary.
- (nullable NSDictionary *)environmentStateForBundle:(NSString *)bundleID selectedIDFV:(nullable NSString *)idfv error:(NSError **)error;
- (nullable NSDictionary *)queryCatalogBundle:(NSString *)bundleID query:(NSDictionary *)query error:(NSError **)error;
- (nullable NSDictionary *)backupDetailBundle:(NSString *)bundleID idfv:(NSString *)idfv error:(NSError **)error;
- (nullable NSDictionary *)backupOverviewBundle:(NSString *)bundleID error:(NSError **)error;
- (nullable NSDictionary *)exportBundle:(NSString *)bundleID idfv:(NSString *)idfv part:(NSString *)part expectedStateSHA:(nullable NSString *)sha error:(NSError **)error;
- (BOOL)importBundle:(NSString *)bundleID idfv:(NSString *)idfv manifest:(NSData *)manifest state:(NSData *)state expectedManifestSHA:(NSString *)sha error:(NSError **)error;
// A nil batch reads the Jar. A nonempty batch merges response Set-Cookie headers.
// The currentIdentityProvider must return the current live IDFV.
- (nullable NSDictionary *)cookiesBundle:(NSString *)bundleID idfv:(NSString *)idfv URL:(NSString *)url
                             setCookies:(nullable NSArray<NSString *> *)headers error:(NSError **)error;
- (BOOL)recheckBundle:(NSString *)bundleID idfv:(NSString *)idfv error:(NSError **)error;
// Restoration into the currently active IDFV is rejected.
// Failed/partial restores stay pending; source identity restrictions still apply.
- (nullable NSDictionary *)restoreBundle:(NSString *)bundleID idfv:(NSString *)idfv
                            saveCurrent:(BOOL)saveCurrent error:(NSError **)error;
- (BOOL)editBundle:(NSString *)bundleID idfv:(NSString *)idfv metadata:(NSDictionary *)metadata error:(NSError **)error;
// Business fields live only in SQLite; order dates use Unix seconds on input.
- (BOOL)editBusinessBundle:(NSString *)bundleID idfv:(NSString *)idfv business:(NSDictionary *)business error:(NSError **)error;
- (BOOL)setDeleteLockedBundle:(NSString *)bundleID idfv:(NSString *)idfv locked:(BOOL)locked error:(NSError **)error;
- (BOOL)deleteBundle:(NSString *)bundleID idfv:(NSString *)idfv error:(NSError **)error;
@end
NS_ASSUME_NONNULL_END
