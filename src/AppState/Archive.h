#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSString *const SHDWStateArchiveErrorDomain;
typedef void (^SHDWStateProgress)(NSDictionary *event);

static inline BOOL SHDWContainerRegistration(NSString *relative) {
    return [relative hasPrefix:@".com.apple.mobile_container_manager."] && ![relative containsString:@"/"];
}

static inline BOOL SHDWSplashBoardData(NSString *relative) {
    return [relative isEqual:@"Library/SplashBoard"] || [relative hasPrefix:@"Library/SplashBoard/"];
}

static inline NSArray<NSString *> *SHDWInstallRootNames(void) {
    return @[@"StoreKit", @"SystemData"];
}

static inline BOOL SHDWCurrentInstallData(NSString *relative) {
    return SHDWSplashBoardData(relative) || [SHDWInstallRootNames() containsObject:relative.pathComponents.firstObject];
}

// Cookie file contents belong to the mutable Jar of the saved environment.
static inline BOOL SHDWCookieFile(NSString *path) {
    return [path.pathExtension isEqual:@"binarycookies"];
}

// A root key is a relative archive prefix, such as containers/data.
// Info contains format, compression, sha256, archiveSize, and entries. Each
// entry records path, type, mode, uid, gid, nanosecond mtime/birthtime,
// size (legacy entries also include a hash) or symlink target. Container roots keep their native timestamps.
// File contents are streamed; only entry metadata and bounded payloads use RAM.
// Metadata covers basic POSIX fields, not xattrs, ACLs or iOS protection classes.
// The PAX creation-time annotation is archive metadata, never an app xattr.
// Capture records one whole-archive digest without rereading entries for validation.
// New captures use fileChecksums=none. Legacy PAX file hashes remain readable.
// Directory verification checks scope, sizes and links without exact metadata or file hashes.
// Throwing from progress cancels the operation and returns an error.
@interface SHDWStateArchive : NSObject
// Copy authorized roots into a new private data directory within a staging
// snapshot. The caller owns staging cleanup on failure.
+ (nullable NSDictionary *)captureDirectoryRoots:(NSDictionary<NSString *, NSString *> *)roots
                                           toPath:(NSString *)path
                                         progress:(nullable SHDWStateProgress)progress
                                            error:(NSError **)error;
// Each external path is one authorized leaf under a shared parent.
+ (nullable NSDictionary *)captureDirectoryRoots:(NSDictionary<NSString *, NSString *> *)roots
                                    externalPaths:(NSDictionary<NSString *, NSString *> *)external
                                           toPath:(NSString *)path
                                         progress:(nullable SHDWStateProgress)progress
                                            error:(NSError **)error;
+ (BOOL)verifyDirectoryPath:(NSString *)path info:(NSDictionary *)info
                    progress:(nullable SHDWStateProgress)progress error:(NSError **)error;
// Inventory metadata and sizes without reading regular file contents.
+ (nullable NSDictionary *)inventoryDirectoryRoots:(NSDictionary<NSString *, NSString *> *)roots
                                               progress:(nullable SHDWStateProgress)progress
                                                  error:(NSError **)error;
// Inventory live App data, excluding system-managed installation data.
+ (nullable NSDictionary *)inventoryDirectoryRoots:(NSDictionary<NSString *, NSString *> *)roots
                                     externalPaths:(nullable NSDictionary<NSString *, NSString *> *)external
                                          progress:(nullable SHDWStateProgress)progress
                                             error:(NSError **)error;
// Directory manifests omit Cookie entries and per-file hashes, including in older inventories.
+ (NSDictionary *)directoryInfoForStorage:(NSDictionary *)info;
// Record the actual directory metadata for a synthetic or modified backup root.
+ (nullable NSDictionary *)directoryEntryAtPath:(NSString *)path name:(NSString *)name error:(NSError **)error;
// Plan only the absolute links affected by a container path change.
+ (nullable NSArray<NSDictionary *> *)directoryLinkRelocations:(NSDictionary *)info
                                                         sources:(NSDictionary *)sources
                                                    destinations:(NSDictionary *)destinations
                                                           error:(NSError **)error;
// Pass -1 for staging to check the original link targets before exchange.
// Applying the same relocations again after interruption is safe.
+ (BOOL)applyDirectoryLinkRelocations:(NSArray<NSDictionary *> *)relocations
                                roots:(NSDictionary *)roots
                              staging:(int)stage
                         fixedParents:(nullable NSSet<NSString *> *)fixedParents
                       updatedEntries:(nullable NSMutableDictionary *)updatedEntries
                                error:(NSError **)error;
+ (nullable NSDictionary *)captureRoots:(NSDictionary<NSString *, NSString *> *)roots
                               payloads:(NSDictionary<NSString *, NSData *> *)payloads
                                 toPath:(NSString *)path
                               progress:(nullable SHDWStateProgress)progress
                                  error:(NSError **)error;
+ (BOOL)verifyPath:(NSString *)path info:(NSDictionary *)info
          progress:(nullable SHDWStateProgress)progress error:(NSError **)error;
+ (nullable NSDictionary<NSString *, NSData *> *)readPayloadsAtPath:(NSString *)path
                                                            info:(NSDictionary *)info
                                                           names:(NSArray<NSString *> *)names
                                                           error:(NSError **)error;
// Callers must preflight the complete archive and stop the target before
// clearing destination contents. Extraction does not delete destination files.
// After all post-extraction writes, synchronizeRoots must precede commit.
+ (BOOL)restorePath:(NSString *)path info:(NSDictionary *)info
              roots:(NSDictionary<NSString *, NSString *> *)roots
           progress:(nullable SHDWStateProgress)progress error:(NSError **)error;
// During legacy conversion, files are extracted into staging and scoped
// absolute symlinks refer to their final live containers.
+ (nullable NSArray<NSDictionary *> *)stageArchiveAtPath:(NSString *)path info:(NSDictionary *)info
              roots:(NSDictionary<NSString *, NSString *> *)roots
          linkRoots:(NSDictionary<NSString *, NSString *> *)linkRoots
           progress:(nullable SHDWStateProgress)progress error:(NSError **)error;
// Persist regular-file data and directories from children to parents without
// following symbolic links. Call after any post-extraction preference writes
// and before committing restoration state. Sync failures leave restore pending.
+ (BOOL)synchronizeRoots:(NSDictionary<NSString *, NSString *> *)roots
               progress:(nullable SHDWStateProgress)progress error:(NSError **)error;
+ (BOOL)verifyRoots:(NSDictionary<NSString *, NSString *> *)roots info:(NSDictionary *)info
           progress:(nullable SHDWStateProgress)progress error:(NSError **)error;
@end
NS_ASSUME_NONNULL_END
