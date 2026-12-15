#import <UIKit/UIKit.h>
@class SHDWInstalledApplication;
NS_ASSUME_NONNULL_BEGIN
@interface SHDWCleanupViewController : UIViewController
- (instancetype)initWithApplication:(SHDWInstalledApplication *)application;
- (void)startCleanup;
@end
NS_ASSUME_NONNULL_END
