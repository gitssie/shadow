#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSString * _Nullable SHDWBackupStatusTitle(NSString * _Nullable status);
FOUNDATION_EXPORT NSString *SHDWBackupBusinessStatusTitle(NSString * _Nullable status);
FOUNDATION_EXPORT NSDictionary<NSString *, NSNumber *> *SHDWBackupOrderDateBounds(NSString * _Nullable period, NSDate *date, NSCalendar *calendar);
FOUNDATION_EXPORT NSString * _Nullable SHDWBackupRegionIndicator(NSDictionary *snapshot);
FOUNDATION_EXPORT NSArray<NSDictionary *> *SHDWBackupDetailFields(NSDictionary *snapshot, NSString * _Nullable currentIDFV);
NS_ASSUME_NONNULL_END
