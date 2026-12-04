#import "Views/SheetViewController.h"
@class SHDWInstalledApplication;
NS_ASSUME_NONNULL_BEGIN
@interface SHDWBackupBusinessViewController : SHDWSheetViewController
- (instancetype)initWithApplication:(SHDWInstalledApplication *)application snapshot:(NSDictionary *)snapshot;
@property(nonatomic, copy, nullable) void (^save)(NSDictionary *business);
@end
NS_ASSUME_NONNULL_END
