#import <UIKit/UIKit.h>
@interface SHDWFingerprintSummaryView : UIControl
@property(nonatomic, copy) void (^cleanupTapped)(void);
@property(nonatomic, copy) void (^gpsTapped)(void);
- (void)showGPSEnabled:(BOOL)enabled refreshAllowed:(BOOL)allowed working:(BOOL)working;
- (void)showSystemVersion:(NSString *)version region:(NSString *)region tlsEnabled:(BOOL)tlsEnabled;
- (void)showUpdatedAt:(NSNumber *)timestamp;
- (void)showUpdatedAt:(NSNumber *)timestamp GPS:(NSDictionary *)gps;
- (void)showUpdatedAt:(NSNumber *)timestamp GPS:(NSDictionary *)gps highlighted:(BOOL)highlighted;
@end
