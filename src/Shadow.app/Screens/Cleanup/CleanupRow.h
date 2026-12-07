#import <UIKit/UIKit.h>

@interface SHDWCleanupRow : UIControl
@property(nonatomic, copy) NSString *step;
@property(nonatomic) BOOL selectedForCleanup;
@property(nonatomic) BOOL progressOnly;
@property(nonatomic, strong, readonly) UILabel *titleLabel;
- (instancetype)initWithStep:(NSString *)step title:(NSString *)title symbol:(NSString *)symbol;
- (void)showState:(NSString *)state message:(NSString *)message;
@end
