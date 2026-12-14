#import <Shadow/Fingerprint.h>
#import <Shadow/FingerprintConfiguration.h>
#import <Shadow/Settings.h>
#import <Shadow/FingerprintState.h>
#import <Shadow/FingerprintBackup.h>
#import <Shadow/SHDWPlugin.h>
#import "Profile.h"
#import "StoredApplication.h"
#import "GPSLookup.h"
#import "SettingsRefresh.h"
#import "../../common.h"

static BOOL SHDWFingerprintStoreFailure(NSError **error, NSInteger code,
                                      NSString *message) {
  if (error) {
    *error = [NSError errorWithDomain:@"me.jjolano.shadow.fingerprint" code:code
                            userInfo:@{NSLocalizedDescriptionKey: message}];
  }
  return NO;
}

static NSDictionary *SHDWSavedProfile(id data) {
  return [data isKindOfClass:NSDictionary.class] && [data count] > 0 &&
      !SHDWFingerprintGPSOnlyData(data) ? [data copy] : nil;
}

@implementation SHDWFingerprintSnapshot
- (instancetype)initWithRecord:(NSDictionary *)record {
  if ((self = [super init])) {
    BOOL registered = SHDWFingerprintApplicationIsRegistered(record);
    _enabled = registered && SHDWFingerprintApplicationEnabled(record);
    _locked = registered && SHDWFingerprintApplicationLocked(record);
    _profile = SHDWSavedProfile(record[@"Fingerprint_Data"]);
    _configuration = [[SHDWFingerprintConfiguration configurationForStoredValue:record[@"Fingerprint_Config"]] copy];
  }
  return self;
}
- (NSString *)displayIdentifier {
  return _profile ? [SHDWFingerprintProfile displayIdentifierForData:_profile] : nil;
}
@end

@implementation SHDWFingerprintStore
+ (NSString *)deviceFingerprintForData:(NSDictionary *)data {
  return [ShadowSettings.sharedInstance isValidFingerprintData:data] ?
      [SHDWFingerprintProfile displayIdentifierForData:data] : nil;
}
+ (instancetype)sharedStore {
  static SHDWFingerprintStore *store;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ store = [self new]; });
  return store;
}

- (BOOL)validIdentifier:(NSString *)bundleID error:(NSError **)error {
  if (![bundleID isKindOfClass:NSString.class] || bundleID.length == 0 ||
      [bundleID rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location != NSNotFound) {
    return SHDWFingerprintStoreFailure(error, 1, @"Invalid application identifier.");
  }
  return YES;
}

- (NSDictionary *)application:(NSString *)bundleID {
  @synchronized(ShadowSettings.sharedInstance) {
    if (![self validIdentifier:bundleID error:nil]) return nil;
    NSUserDefaults *defaults = ShadowSettings.sharedInstance.userDefaults;
    [defaults synchronize];
    id app = [defaults objectForKey:bundleID];
    return [app isKindOfClass:NSDictionary.class] ? app : [ShadowSettings.sharedInstance storedFingerprintApplicationForIdentifier:bundleID];
  }
}

- (SHDWFingerprintSnapshot *)snapshotForApplication:(NSString *)bundleID {
  return [[SHDWFingerprintSnapshot alloc] initWithRecord:[self application:bundleID]];
}

- (NSArray<NSString *> *)registeredBundleIdentifiers {
  @synchronized(ShadowSettings.sharedInstance) {
    NSUserDefaults *defaults = ShadowSettings.sharedInstance.userDefaults;
    [defaults synchronize];
    NSDictionary *domain = [defaults persistentDomainForName:@SHADOW_PREFS_PLIST];
    NSMutableArray *identifiers = [NSMutableArray new];
    for (NSString *key in domain) {
      id app = domain[key];
      if ([app isKindOfClass:NSDictionary.class] &&
          SHDWFingerprintApplicationIsRegistered(app) &&
          [self validIdentifier:key error:nil]) {
        [identifiers addObject:key];
      }
  }
  return [identifiers sortedArrayUsingSelector:@selector(compare:)];
  }
}

- (NSDictionary *)profileForBundleIdentifier:(NSString *)bundleID {
  if (![self validIdentifier:bundleID error:nil]) return nil;
  id data = [self application:bundleID][@"Fingerprint_Data"];
  return SHDWSavedProfile(data);
}

- (BOOL)saveApplication:(NSDictionary *)app identifier:(NSString *)bundleID
                 error:(NSError **)error {
  NSUserDefaults *defaults = ShadowSettings.sharedInstance.userDefaults;
  id previous = [defaults objectForKey:bundleID];
  [defaults setObject:app forKey:bundleID];
  if (![defaults synchronize]) {
    if (previous) [defaults setObject:previous forKey:bundleID];
    else [defaults removeObjectForKey:bundleID];
    [defaults synchronize];
    return SHDWFingerprintStoreFailure(error, 3, @"Unable to save application settings.");
  }
  return YES;
}

- (BOOL)registerApplication:(NSString *)bundleID error:(NSError **)error {
  @synchronized(ShadowSettings.sharedInstance) {
    if (![self validIdentifier:bundleID error:error]) return NO;
    NSMutableDictionary *app = [[self application:bundleID] mutableCopy] ?: [NSMutableDictionary new];
    BOOL alreadyRegistered = SHDWFingerprintApplicationIsRegistered(app);
    app[@"Fingerprint_Managed"] = @YES;
    if (!app[@"Fingerprint_Enabled"]) app[@"Fingerprint_Enabled"] = @YES;
    if (!app[@"Fingerprint_Locked"]) app[@"Fingerprint_Locked"] = @NO;
    if (!alreadyRegistered && !app[@"Fingerprint_Config"]) {
      NSMutableDictionary *configuration = [SHDWFingerprintConfiguration.defaultConfiguration mutableCopy];
      configuration[@"UpdatedAt"] = @(NSDate.date.timeIntervalSince1970);
      app[@"Fingerprint_Config"] = configuration;
    }
    app[SHDWAppEnabledID] = @YES;
    [app removeObjectForKey:SHDWAppDisabledID];
    return [self saveApplication:app identifier:bundleID error:error];
  }
}

- (BOOL)refreshApplication:(NSString *)bundleID error:(NSError **)error {
  return [self refreshApplication:bundleID replaceBackedData:NO error:error];
}

- (NSDictionary *)registeredEnabledApplication:(NSString *)bundleID error:(NSError **)error {
  if (![self validIdentifier:bundleID error:error]) return nil;
  NSDictionary *app = [self application:bundleID];
  if (!SHDWFingerprintApplicationIsRegistered(app)) {
    SHDWFingerprintStoreFailure(error, 4, @"Application is not registered.");
    return nil;
  }
  if (!SHDWFingerprintApplicationEnabled(app)) {
    SHDWFingerprintStoreFailure(error, 5, @"Fingerprint is disabled.");
    return nil;
  }
  return app;
}

- (NSDictionary *)GPSForApplicationRecord:(NSDictionary *)app error:(NSError **)error {
  NSDictionary *gps = SHDWPrepareFingerprintGPS(app);
  if (!gps) {
    SHDWFingerprintStoreFailure(error, 8, @"Could not prepare the GPS fingerprint.");
  }
  return gps;
}

- (NSDictionary *)prepareGPSForApplication:(NSString *)bundleID error:(NSError **)error {
  NSDictionary *app = [self registeredEnabledApplication:bundleID error:error];
  return app ? [self GPSForApplicationRecord:app error:error] : nil;
}

- (BOOL)refreshApplication:(NSString *)bundleID replaceBackedData:(BOOL)replaceBackedData error:(NSError **)error {
  NSDictionary *app = [self registeredEnabledApplication:bundleID error:error];
  if (!app) return NO;
  if (!replaceBackedData && SHDWFingerprintDataIsReadOnly(bundleID, app[@"Fingerprint_Data"])) return YES;
  if (!SHDWFingerprintLockAllows(SHDWFingerprintApplicationLocked(app), SHDWFingerprintLockOperationRefresh)) {
    return SHDWFingerprintStoreFailure(error, 6, @"Fingerprint is locked.");
  }

  NSDictionary *gps = [self GPSForApplicationRecord:app error:error];
  return gps && [self refreshApplication:bundleID replaceBackedData:replaceBackedData preparedGPS:gps error:error];
}

- (BOOL)refreshApplication:(NSString *)bundleID replaceBackedData:(BOOL)replaceBackedData preparedGPS:(NSDictionary *)gps error:(NSError **)error {
  @synchronized(ShadowSettings.sharedInstance) {
    NSDictionary *app = [self registeredEnabledApplication:bundleID error:error];
    if (!app) return NO;
    if (!replaceBackedData && SHDWFingerprintDataIsReadOnly(bundleID, app[@"Fingerprint_Data"])) return YES;
    if (!SHDWFingerprintLockAllows(SHDWFingerprintApplicationLocked(app), SHDWFingerprintLockOperationRefresh)) {
      return SHDWFingerprintStoreFailure(error, 6, @"Fingerprint is locked.");
    }
    if (![ShadowSettings.sharedInstance refreshFingerprintDataForIdentifier:bundleID lockOnSuccess:YES
                                                           replaceBackedData:replaceBackedData preparedGPS:gps]) {
      return SHDWFingerprintStoreFailure(error, 2, @"Unable to generate a valid device profile.");
    }
    return YES;
  }
}

- (BOOL)removeApplication:(NSString *)bundleID error:(NSError **)error {
  @synchronized(ShadowSettings.sharedInstance) {
    if (![self validIdentifier:bundleID error:error]) return NO;
    NSDictionary *existing = [self application:bundleID];
    if (!SHDWFingerprintLockAllows(SHDWFingerprintApplicationLocked(existing), SHDWFingerprintLockOperationRemove)) {
      return SHDWFingerprintStoreFailure(error, 6, @"Fingerprint is locked.");
    }
    if (!existing[@"Fingerprint_Data"] && !existing[@"Fingerprint_Managed"] &&
        !existing[@"Fingerprint_Enabled"] && !existing[@"Fingerprint_Locked"] &&
        !existing[@"Fingerprint_Config"]) return YES;
    NSMutableDictionary *app = [existing mutableCopy];
    [app removeObjectForKey:@"Fingerprint_Config"];
    [app removeObjectForKey:@"Fingerprint_Data"];
    [app removeObjectForKey:@"Fingerprint_Managed"];
    [app removeObjectForKey:@"Fingerprint_Enabled"];
    [app removeObjectForKey:@"Fingerprint_Locked"];
    return [self saveApplication:app identifier:bundleID error:error];
  }
}

- (NSDictionary *)configurationForApplication:(NSString *)bundleID {
  id configuration = [self application:bundleID][@"Fingerprint_Config"];
  return [SHDWFingerprintConfiguration configurationForStoredValue:configuration];
}

- (BOOL)setConfiguration:(NSDictionary *)configuration forApplication:(NSString *)bundleID error:(NSError **)error {
  @synchronized(ShadowSettings.sharedInstance) {
    if (![self validIdentifier:bundleID error:error]) return NO;
    NSDictionary *existing = [self application:bundleID];
    if (!SHDWFingerprintApplicationIsRegistered(existing))
      return SHDWFingerprintStoreFailure(error, 4, @"Application is not registered.");
    if (!SHDWFingerprintLockAllows(SHDWFingerprintApplicationLocked(existing), SHDWFingerprintLockOperationConfiguration))
      return SHDWFingerprintStoreFailure(error, 6, @"Fingerprint is locked.");
    NSDictionary *validated = [SHDWFingerprintConfiguration configurationByValidating:configuration error:error];
    if (!validated) return NO;
    if (SHDWGPSConfigEnabled(validated) != SHDWGPSConfigEnabled(existing[@"Fingerprint_Config"]))
      return SHDWFingerprintStoreFailure(error, 7, @"Invalid fingerprint configuration.");
    NSMutableDictionary *updated = [validated mutableCopy];
    updated[@"UpdatedAt"] = @(NSDate.date.timeIntervalSince1970);
    NSMutableDictionary *app = [existing mutableCopy];
    app[@"Fingerprint_Config"] = updated;
    return [self saveApplication:app identifier:bundleID error:error];
  }
}

- (BOOL)setGPSEnabled:(BOOL)enabled forApplication:(NSString *)bundleID error:(NSError **)error {
  if (![self validIdentifier:bundleID error:error]) return NO;
  NSDictionary *previous = [self application:bundleID];
  if (!SHDWFingerprintApplicationIsRegistered(previous))
    return SHDWFingerprintStoreFailure(error, 4, @"Application is not registered.");
  if (!SHDWFingerprintLockAllows(SHDWFingerprintApplicationLocked(previous), SHDWFingerprintLockOperationGPSEnabled))
    return SHDWFingerprintStoreFailure(error, 6, @"Fingerprint is locked.");

  NSDictionary *fetched = nil;
  NSDictionary *preparedSample = nil;
  id previousData = previous[@"Fingerprint_Data"];
  id previousAnchor = [previousData isKindOfClass:NSDictionary.class] ? previousData[@"GPSAnchor"] : nil;
  id previousSample = [previousData isKindOfClass:NSDictionary.class] ? previousData[@"GPS"] : nil;
  BOOL completeSample = SHDWGPSSampleMatchesAnchor(previousSample, previousAnchor) &&
      SHDWGPSAltitudeValid(previousSample[@"Altitude"]);
  if (enabled && !SHDWGPSDataValid(previousAnchor)) {
    fetched = SHDWFetchFingerprintGPS();
    if (!SHDWGPSDataValid(fetched))
      return SHDWFingerprintStoreFailure(error, 8, @"Could not get the location of the current public IP.");
  }
  if (enabled && !completeSample) {
    NSDictionary *sample = SHDWGPSSampleMatchesAnchor(previousSample, previousAnchor)
        ? previousSample : (fetched ?: previousAnchor);
    preparedSample = SHDWFingerprintGPSWithAltitude(sample);
    if (!preparedSample)
      return SHDWFingerprintStoreFailure(error, 8, @"Could not prepare the GPS fingerprint.");
  }

  @synchronized(ShadowSettings.sharedInstance) {
    NSDictionary *current = [self application:bundleID];
    if (!SHDWFingerprintApplicationIsRegistered(current))
      return SHDWFingerprintStoreFailure(error, 4, @"Application is not registered.");
    if (!SHDWFingerprintLockAllows(SHDWFingerprintApplicationLocked(current), SHDWFingerprintLockOperationGPSEnabled))
      return SHDWFingerprintStoreFailure(error, 6, @"Fingerprint is locked.");

    id data = current[@"Fingerprint_Data"];
    BOOL hasData = [data isKindOfClass:NSDictionary.class];
    id anchor = hasData ? data[@"GPSAnchor"] : nil;
    id sample = hasData ? data[@"GPS"] : nil;
    BOOL validAnchor = SHDWGPSDataValid(anchor);
    BOOL validSample = SHDWGPSSampleMatchesAnchor(sample, anchor);
    BOOL complete = validSample && SHDWGPSAltitudeValid(sample[@"Altitude"]);
    if (enabled == SHDWGPSConfigEnabled(current[@"Fingerprint_Config"]) &&
        (!enabled || complete))
      return YES;
    if (enabled && !validAnchor) {
      if (!fetched || ![previous isEqual:current])
        return SHDWFingerprintStoreFailure(error, 8, @"Could not prepare the GPS fingerprint.");
      anchor = fetched;
    }
    if (enabled && !complete && (!preparedSample || ![previous isEqual:current]))
      return SHDWFingerprintStoreFailure(error, 8, @"Could not prepare the GPS fingerprint.");

    NSMutableDictionary *app = [current mutableCopy];
    NSMutableDictionary *configuration = [[self configurationForApplication:bundleID] mutableCopy];
    configuration[@"GPS"] = @{@"Enabled":@(enabled)};
    configuration[@"UpdatedAt"] = @(NSDate.date.timeIntervalSince1970);
    app[@"Fingerprint_Config"] = configuration;
    if (enabled && !complete) {
      NSMutableDictionary *updated = hasData ? [data mutableCopy] : [NSMutableDictionary new];
      updated[@"GPSAnchor"] = anchor;
      updated[@"GPS"] = preparedSample;
      app[@"Fingerprint_Data"] = updated;
    }
    return [self saveApplication:app identifier:bundleID error:error];
  }
}

- (BOOL)refreshGPSForApplication:(NSString *)bundleID error:(NSError **)error {
  NSDictionary *previous = [self registeredEnabledApplication:bundleID error:error];
  if (!previous) return NO;
  if (!SHDWFingerprintLockAllows(SHDWFingerprintApplicationLocked(previous), SHDWFingerprintLockOperationRefreshGPS))
    return SHDWFingerprintStoreFailure(error, 6, @"Fingerprint is locked.");
  if (!SHDWGPSConfigEnabled(previous[@"Fingerprint_Config"]))
    return SHDWFingerprintStoreFailure(error, 8, @"GPS fingerprint is disabled.");

  NSDictionary *anchor = SHDWFetchFingerprintGPS();
  if (!SHDWGPSDataValid(anchor))
    return SHDWFingerprintStoreFailure(error, 8, @"Could not get the location of the current public IP.");
  NSDictionary *candidate = @{@"Fingerprint_Config":previous[@"Fingerprint_Config"],
                            @"Fingerprint_Data":@{@"GPSAnchor":anchor}};
  NSDictionary *prepared = SHDWPrepareFingerprintGPS(candidate);
  if (!SHDWPreparedFingerprintGPSValid(candidate, prepared))
    return SHDWFingerprintStoreFailure(error, 8, @"Could not prepare the GPS fingerprint.");
  @synchronized(ShadowSettings.sharedInstance) {
    NSDictionary *current = [self application:bundleID];
    if (![current isEqual:previous])
      return SHDWFingerprintStoreFailure(error, 8, @"Fingerprint changed. Please try again.");
    NSMutableDictionary *app = [current mutableCopy];
    id existing = current[@"Fingerprint_Data"];
    NSMutableDictionary *data = [existing isKindOfClass:NSDictionary.class] ? [existing mutableCopy] : [NSMutableDictionary new];
    data[@"GPSAnchor"] = prepared[@"Anchor"];
    data[@"GPS"] = prepared[@"GPS"];
    app[@"Fingerprint_Data"] = data;
    return [self saveApplication:app identifier:bundleID error:error];
  }
}

- (BOOL)enabledForApplication:(NSString *)bundleID {
  NSDictionary *app = [self application:bundleID];
  return SHDWFingerprintApplicationIsRegistered(app) &&
         SHDWFingerprintApplicationEnabled(app);
}

- (BOOL)lockedForApplication:(NSString *)bundleID {
  NSDictionary *app = [self application:bundleID];
  return SHDWFingerprintApplicationIsRegistered(app) &&
         SHDWFingerprintApplicationLocked(app);
}

- (BOOL)setStateValue:(BOOL)value key:(NSString *)key
    forApplication:(NSString *)bundleID error:(NSError **)error {
  if (![self validIdentifier:bundleID error:error]) return NO;
  @synchronized(ShadowSettings.sharedInstance) {
    NSDictionary *existing = [self application:bundleID];
    if (!SHDWFingerprintApplicationIsRegistered(existing)) {
      return SHDWFingerprintStoreFailure(error, 4, @"Application is not registered.");
    }
    NSMutableDictionary *app = [existing mutableCopy];
    app[key] = @(value);
    if ([key isEqualToString:SHDWAppEnabledID]) [app removeObjectForKey:SHDWAppDisabledID];
    return [self saveApplication:app identifier:bundleID error:error];
  }
}

- (BOOL)setEnabled:(BOOL)value forApplication:(NSString *)bundleID error:(NSError **)error {
  return [self setStateValue:value key:@"Fingerprint_Enabled" forApplication:bundleID error:error];
}

- (BOOL)setLocked:(BOOL)value forApplication:(NSString *)bundleID error:(NSError **)error {
  return [self setStateValue:value key:@"Fingerprint_Locked" forApplication:bundleID error:error];
}

- (BOOL)aggressiveForApplication:(NSString *)bundleID {
  if (![self validIdentifier:bundleID error:nil]) return NO;
  return [[ShadowSettings.sharedInstance getPreferencesForIdentifier:bundleID][SHDWDetectorAggressiveID] boolValue];
}

- (BOOL)shadowEnabledForApplication:(NSString *)bundleID {
  if (![self validIdentifier:bundleID error:nil]) return NO;
  return [[ShadowSettings.sharedInstance getPreferencesForIdentifier:bundleID][SHDWAppEnabledID] boolValue];
}

- (BOOL)setShadowEnabled:(BOOL)value forApplication:(NSString *)bundleID error:(NSError **)error {
  return [self setStateValue:value key:SHDWAppEnabledID forApplication:bundleID error:error];
}

- (BOOL)setAggressive:(BOOL)value forApplication:(NSString *)bundleID error:(NSError **)error {
  @synchronized(ShadowSettings.sharedInstance) {
    if (![self validIdentifier:bundleID error:error]) return NO;
    NSMutableDictionary *app = [[self application:bundleID] mutableCopy] ?: [NSMutableDictionary new];
    app[SHDWDetectorAggressiveID] = @(value);
    return [self saveApplication:app identifier:bundleID error:error];
  }
}

- (NSString *)deviceFingerprintForApplication:(NSString *)bundleID {
  NSDictionary *data = [self profileForBundleIdentifier:bundleID];
  return data ? [SHDWFingerprintProfile displayIdentifierForData:data] : nil;
}
@end
