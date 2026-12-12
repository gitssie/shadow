#import "Views/SheetViewController.h"
@interface SHDWIPSwitchDialogViewController : SHDWSheetViewController
+ (void)presentFromViewController:(UIViewController *)controller;
- (instancetype)initWithEntries:(NSArray<NSDictionary<NSString *, NSString *> *> *)entries;
- (instancetype)initWithEntry:(NSDictionary<NSString *, NSString *> *)entry;
@end
