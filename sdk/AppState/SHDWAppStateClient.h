#import <Foundation/Foundation.h>
#import "SHDWAppStateCatalogQuery.h"
NS_ASSUME_NONNULL_BEGIN
typedef void (^SHDWAppStateClientProgress)(NSDictionary *event);
// Synchronous transport; invoke on a worker queue. Progress uses the calling queue.
// The installed Shadow helper owns all storage and device operations.
// Manager uses queryCatalog for pages and environmentState for current, recovery
// and optional selected (idfv) summaries. externalQueryCatalog forbids refresh.
// externalEnvironmentState takes an empty request and returns current and recovery summaries.
// externalBackupDetail returns saved metadata and the optional Fingerprint_Data binary plist.
// Errors preserve errorCode (stable machine string), sourceDomain/sourceCode,
// optional posixCode, helperDetails, stateMayBePartial and outcomeUnknown.
// NSUnderlyingErrorKey reconstructs the source NSError and optional POSIX cause.
// Consumers must classify errorCode, never the localized description.
@class SHDWAppStateCookieJar;
@interface SHDWAppStateClient : NSObject
@property(nonatomic) NSTimeInterval timeout;
- (SHDWAppStateCookieJar *)cookieJarForBundleIdentifier:(NSString *)bundleIdentifier idfv:(NSString *)idfv;
- (instancetype)initWithHelperPath:(NSString *)helperPath;
- (nullable id)invokeAction:(NSString *)action bundleIdentifier:(NSString *)bundleIdentifier
                   request:(NSDictionary *)request progress:(nullable SHDWAppStateClientProgress)progress
                     error:(NSError **)error;
@end
// Synchronous, like the client. Invoke from a worker queue.
@interface SHDWAppStateCookieJar : NSObject
@property(nonatomic, copy) NSString *requester; // phone (default) or rv, matching backup ownership.
- (nullable NSArray<NSDictionary *> *)getCookies:(NSURL *)url error:(NSError **)error;
- (nullable NSString *)getCookieString:(NSURL *)url error:(NSError **)error;
- (BOOL)setCookie:(NSString *)header URL:(NSURL *)url error:(NSError **)error;
- (BOOL)setCookies:(NSArray<NSString *> *)headers URL:(NSURL *)url error:(NSError **)error;
@end
NS_ASSUME_NONNULL_END
