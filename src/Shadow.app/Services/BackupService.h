#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
typedef void (^SHDWBackupProgress)(NSDictionary *event);
typedef void (^SHDWBackupCompletion)(id _Nullable result, NSError * _Nullable error);
@interface SHDWBackupService : NSObject
@property(atomic, readonly) BOOL running;
@property(nonatomic, copy, readonly) NSString *bundleIdentifier;
- (instancetype)initWithBundleIdentifier:(NSString *)bundleIdentifier;
- (void)loadCurrentSnapshot:(void (^)(NSDictionary * _Nullable snapshot, NSError * _Nullable error))completion;
- (void)loadEnvironmentForIDFV:(nullable NSString *)idfv
                    completion:(void (^)(NSDictionary * _Nullable state, NSError * _Nullable error))completion;
- (void)loadCatalogForSearch:(NSString *)search region:(nullable NSString *)region businessStatus:(nullable NSString *)status
                  orderedFrom:(nullable NSNumber *)from orderedTo:(nullable NSNumber *)to sortByOrderDate:(BOOL)byOrder
                       offset:(NSUInteger)offset refresh:(BOOL)refresh ascending:(BOOL)ascending
                   completion:(void (^)(NSDictionary * _Nullable page, NSError * _Nullable error))completion;
- (void)performAction:(NSString *)action request:(NSDictionary *)request
             progress:(nullable SHDWBackupProgress)progress completion:(SHDWBackupCompletion)completion;
@end
NS_ASSUME_NONNULL_END
