#import "Views/SheetViewController.h"
@class SHDWInstalledApplication, SHDWBackupService;

NS_ASSUME_NONNULL_BEGIN
@interface SHDWBackupPromptViewController : SHDWSheetViewController
@property(nonatomic, copy, nullable) void (^openDirectCleanup)(void);
- (instancetype)initWithApplication:(SHDWInstalledApplication *)application service:(SHDWBackupService *)service;
@end
NS_ASSUME_NONNULL_END
