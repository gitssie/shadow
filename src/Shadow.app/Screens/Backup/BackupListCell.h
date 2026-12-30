#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString *SHDWBackupDate(id _Nullable value);

@interface SHDWBackupListCell : UITableViewCell
@property(nonatomic, strong, readonly, nullable) NSDictionary *snapshot;
@property(nonatomic, strong, readonly) UIButton *businessButton;
@property(nonatomic, strong, readonly) UIButton *actionsButton;
- (void)configureWithSnapshot:(NSDictionary *)snapshot current:(BOOL)current;
@end

NS_ASSUME_NONNULL_END
