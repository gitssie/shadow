#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
__attribute__((visibility("default")))
@interface SHDWFingerprintConfiguration : NSObject
+ (NSDictionary *)defaultConfiguration;
// Missing or invalid saved settings retain the legacy defaults.
+ (NSDictionary *)configurationForStoredValue:(nullable id)value;
+ (NSArray<NSString *> *)supportedAdvertisingModes;
+ (NSArray<NSString *> *)supportedRadioTechnologies;
+ (BOOL)usesCurlTransportForConfiguration:(NSDictionary *)configuration;
+ (BOOL)usesNetworkPrivacyForConfiguration:(nullable NSDictionary *)configuration;
+ (nullable NSString *)curlTransportProfileForConfiguration:(NSDictionary *)configuration systemVersion:(nullable NSString *)systemVersion;
// Region determines language and time zone, including native pass-through.
+ (NSArray<NSString *> *)supportedLocalizationRegions;
+ (nullable NSDictionary *)localizationForRegion:(NSString *)region;
+ (nullable NSDictionary *)localizationForLanguage:(NSString *)language;
// Region-linked default: native, FR, GB or US.
+ (nullable NSString *)timeZoneForRegion:(NSString *)region;
+ (nullable NSDictionary *)configurationByValidating:(id)value error:(NSError * _Nullable * _Nullable)error;
+ (NSArray<NSDictionary *> *)systemProfilesForCurrentDevice;
+ (nullable NSDictionary *)systemProfileForConfiguration:(NSDictionary *)configuration;
+ (NSDictionary *)resolvedSystemForConfiguration:(NSDictionary *)configuration;
// Concrete process snapshot: LocaleIdentifier, Languages, TimeZone, CountryCode, OverridesSystem.
+ (nullable NSDictionary *)resolvedLocalizationForConfiguration:(NSDictionary *)configuration;
@end
NS_ASSUME_NONNULL_END
