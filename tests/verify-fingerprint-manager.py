"""Execute the shared manager API and production Settings against an isolated suite."""
from pathlib import Path
import re
import subprocess
import sys
import tempfile

if sys.platform != "darwin":
    raise SystemExit("This optional check requires macOS Foundation")
root = Path(__file__).resolve().parents[1]
framework = root / "src/Shadow.framework"

def without_imports(path):
    return "\n".join(line for line in path.read_text().splitlines()
                     if not line.startswith("#import"))

ui = (root / "src/Shadow.app/Screens/Fingerprint/FingerprintDetailViewController.m").read_text()
assert "return section == 0 ? 10 : 2;" in ui
row_count = int(re.search(r"return section == 0 \? (\d+) : 2;", ui).group(1))
label_expression = re.search(r"NSArray \*labels = (@\[.*?\]);", ui).group(1)
identifier_expression = re.search(r"cell.accessibilityIdentifier = (@\[.*?\])\[indexPath.row\];", ui).group(1)
assert 'SHDWText(@"TLS fingerprint")' in label_expression
assert 'SHDWText(@"GPS fingerprint")' in label_expression
assert 'SHDWText(@"Network privacy")' in label_expression

assert "webUserAgentChanged:" not in ui
assert "indexPath.row > 6) return;" in ui
assert "titleForFooterInSection" not in ui
tls_row = ui.split("else if (indexPath.row == 8) {", 1)[1].split("} else if", 1)[0]
assert "usesCurlTransportForConfiguration:configuration" in tls_row
assert "toggle.enabled = !locked" in tls_row
assert '@"fingerprint.tls"' in tls_row and "@selector(tlsChanged:)" in tls_row
tls_handler = re.search(r"- \(void\)tlsChanged:\(UISwitch \*\)toggle \{.*?\n\}", ui, re.S)
assert tls_handler
switch_save = re.search(r"- \(NSDictionary \*\)saveSwitchConfiguration:.*?\n\}", ui, re.S)
assert switch_save
gps_row = ui.split("else if (indexPath.row == 9) {", 1)[1].split("} else", 1)[0]
assert '@"fingerprint.gps"' in gps_row and "@selector(gpsChanged:)" in gps_row
gps_handler = re.search(r"- \(void\)gpsChanged:\(UISwitch \*\)toggle \{.*?\n\}", ui, re.S)
assert gps_handler and "setGPSEnabled:" in gps_handler.group(0)
privacy_row=ui.split("else if (indexPath.row == 7) {",1)[1].split("} else",1)[0]
assert "usesNetworkPrivacyForConfiguration:configuration" in privacy_row
assert "toggle.enabled = !locked" in privacy_row
assert '@"fingerprint.network-privacy"' in privacy_row and "@selector(networkPrivacyChanged:)" in privacy_row
privacy_handler=re.search(r"- \(void\)networkPrivacyChanged:\(UISwitch \*\)toggle \{.*?\n\}",ui,re.S)
assert privacy_handler

home = (root / "src/Shadow.app/Screens/Home/HomeViewController.m").read_text()
refresh = home[home.index("NSDictionary *before ="):home.index("- (void)activityChanged")]
assert refresh.index("NSDictionary *before =") < refresh.index("BOOL success =") < refresh.index("BOOL changed =")
assert "![before isEqual:[store profileForBundleIdentifier:identifier]]" in refresh
assert "if (success && changed &&" in refresh and "else if (!success) SHDWShowError" in refresh

source = r'''
#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <CoreLocation/CoreLocation.h>
#import <Shadow/Settings.h>
#import <Shadow/SHDWPlugin.h>
#import <Shadow/Fingerprint.h>
#import <Shadow/FingerprintConfiguration.h>
#import <Shadow/FingerprintVersion.h>
#import <CoreFoundation/CoreFoundation.h>
#import <Shadow/FingerprintState.h>
#import <Shadow/FingerprintOwner.h>
#import <Shadow/FingerprintAdvertising.h>
#import <Shadow/FingerprintBattery.h>
#import <Shadow/FingerprintVolumeTime.h>
#import "GPSLookup.h"
#import <objc/runtime.h>
#import "SettingsRefresh.h"
#include <sys/stat.h>
static NSString *backupFixtureRoot;
static NSDictionary *gpsFixture;
static NSUInteger gpsLookups;
static void (^gpsFetchMutation)(void);
static NSDictionary *managerFetchFingerprintGPS(void) {
  gpsLookups++;
  if(gpsFetchMutation) { void (^mutation)(void) = gpsFetchMutation; gpsFetchMutation = nil; mutation(); }
  NSMutableDictionary *gps = [gpsFixture mutableCopy];
  [gps removeObjectForKey:@"Altitude"];
  return SHDWFingerprintGPSWithAltitude(gps);
}
#define SHDWFetchFingerprintGPS managerFetchFingerprintGPS
#define SHDW_FINGERPRINT_BACKUP_ROOT backupFixtureRoot.fileSystemRepresentation
#import <Shadow/FingerprintBackup.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <math.h>
#include <assert.h>
#include <string.h>
#define SHADOW_PREFS_PLIST "shadow-manager-host-tests"
#define JBPath(path) (path)
static const char *managerProductType = "iPhone14,5";
static BOOL managerFailVersionQueries;
static int managerSysctl(const char *name, void *out, size_t *length, void *input, size_t inputLength) {
  assert(!input && !inputLength);
  if (!strcmp(name, "hw.machine")) {
    assert(*length > strlen(managerProductType));
    strcpy(out, managerProductType); *length = strlen(managerProductType) + 1; return 0;
  }
  const char *nativeValue = NULL;
  if (!strcmp(name,"kern.osproductversion")) nativeValue = "15.8.8";
  if (!strcmp(name,"kern.osversion")) nativeValue = "19H440";
  if (!strcmp(name,"kern.osrelease")) nativeValue = "21.6.0";
  if (!strcmp(name,"kern.version")) nativeValue = "native-kernel-from-sysctl";
  if (nativeValue) {
    if (managerFailVersionQueries) return -1;
    assert(*length >= strlen(nativeValue)+1);
    strcpy(out,nativeValue); *length=strlen(nativeValue)+1; return 0;
  }
  if (!strcmp(name, "kern.boottime")) {
    struct timeval boot = {(time_t)(NSDate.date.timeIntervalSince1970 - 3 * 86400), 0};
    memcpy(out, &boot, sizeof boot); *length = sizeof boot; return 0;
  }
  assert(!strcmp(name, "kern.bootsessionuuid"));
  const char *value = "00112233-4455-6677-8899-AABBCCDDEEFF";
  strcpy(out, value); *length = strlen(value) + 1; return 0;
}
static int managerStat(const char *path, struct stat *value) {
  assert(!strcmp(path, "/private/var")); memset(value, 0, sizeof *value);
  value->st_birthtimespec.tv_sec = (time_t)(NSDate.date.timeIntervalSince1970 - 5 * 86400);
  return 0;
}
#define sysctlbyname managerSysctl
#define stat(path, value) managerStat(path, value)
NSDictionary *SHDWDefaultHookSettings(void) { return @{SHDWUniversalFingerprintID:@YES}; }
'''
source += without_imports(framework / "SettingsMigration.m")
source += "\n" + without_imports(framework / "Settings.m")
source += "\n" + (framework / "Fingerprint/Profile.h").read_text()
source += r'''
NSDictionary *SHDWFingerprintInputsForData(NSDictionary *data) {
  if (![data[@"MemoryDelta"] isKindOfClass:NSNumber.class]) return nil;
  return @{@"deviceType":@"iPhone", @"deviceModel":@"D17AP",
           @"displayResolution":@"1170.0x2532.0", @"displayScale":@"3.0",
           @"memorySize":[NSString stringWithFormat:@"%lld", 3824435200LL + [data[@"MemoryDelta"] longLongValue]],
           @"processorCount":@"6", @"biometryType":@"Face ID"};
}
'''
source += "\n" + without_imports(framework / "Fingerprint/Profile.m")
source += "\n" + without_imports(framework / "Fingerprint/Configuration.m")
source += "\n" + without_imports(framework / "Fingerprint/Store.m")
source += "\nstatic void verifyManagerRowCatalog(void) {\n"
source += "NSArray *labels = " + label_expression.replace("SHDWText(", "(") + ";\n"
source += "NSArray *identifiers = " + identifier_expression + ";\n"
source += f"assert(labels.count == {row_count} && identifiers.count == {row_count});\n"
source += "for (NSUInteger row=0; row<labels.count; row++) { assert([labels[row] length]); assert([identifiers[row] length]); }\n"
source += 'assert([labels[7] isEqual:@"Network privacy"]); assert([identifiers[7] isEqual:@"fingerprint.network-privacy-row"]);\nassert([labels[8] isEqual:@"TLS fingerprint"]); assert([identifiers[8] isEqual:@"fingerprint.tls-row"]);\nassert([labels[9] isEqual:@"GPS fingerprint"]); assert([identifiers[9] isEqual:@"fingerprint.gps-row"]);\n}\n'
source += r'''
@interface UISwitch : NSObject
@property(nonatomic) BOOL on;
@end
@implementation UISwitch
@end
@interface TLSStoreDouble : NSObject
@property(nonatomic) BOOL locked;
@property(nonatomic, copy) NSDictionary *configuration;
+ (instancetype)sharedStore;
- (NSDictionary *)configurationForApplication:(NSString *)identifier;
@end
@implementation TLSStoreDouble
+ (instancetype)sharedStore { static TLSStoreDouble *store; if (!store) store = [self new]; return store; }
- (NSDictionary *)configurationForApplication:(NSString *)identifier { assert([identifier isEqual:@"tls.app"]); return self.configuration; }
@end
@interface TLSControllerDouble : NSObject
@property(nonatomic, strong) TLSStoreDouble *snapshot;
@property(nonatomic) NSUInteger reloads;
- (TLSControllerDouble *)tableView;
- (void)reloadData;
- (void)readSnapshot;
@property(nonatomic, copy) NSString *bundleIdentifier;
@property(nonatomic) BOOL saveFails;
- (BOOL)saveConfiguration:(NSDictionary *)configuration;
- (void)tlsChanged:(UISwitch *)toggle;
- (void)networkPrivacyChanged:(UISwitch *)toggle;
@end
@implementation TLSControllerDouble
- (TLSControllerDouble *)tableView { return self; }
- (void)reloadData { self.reloads++; }
- (void)readSnapshot {
    self.snapshot = TLSStoreDouble.sharedStore;
}
- (BOOL)saveConfiguration:(NSDictionary *)configuration {
    if (self.saveFails) return NO;
    TLSStoreDouble.sharedStore.configuration = configuration; return YES;
}
'''
source += switch_save.group(0) + "\n"
source += tls_handler.group(0).replace("[SHDWFingerprintStore sharedStore]", "[TLSStoreDouble sharedStore]")
source += "\n" + privacy_handler.group(0).replace("[SHDWFingerprintStore sharedStore]", "[TLSStoreDouble sharedStore]")
source += r'''
@end
static void verifyTLSManager(void) {
    TLSStoreDouble *store = TLSStoreDouble.sharedStore;
    TLSControllerDouble *controller = [TLSControllerDouble new]; controller.bundleIdentifier = @"tls.app";
    UISwitch *toggle = [UISwitch new];
    NSDictionary *networkOriginal = @{@"Network":@{@"RadioTechnologies":@[@"5g"], @"FutureField":@"preserved"}, @"System":@{@"Mode":@"native"}};
    store.configuration = networkOriginal; toggle.on = YES; [controller tlsChanged:toggle];
    assert([store.configuration[@"Network"][@"Transport"] isEqual:@"auto"]);
    assert([store.configuration[@"Network"][@"RadioTechnologies"] isEqual:networkOriginal[@"Network"][@"RadioTechnologies"]]);
    assert([store.configuration[@"Network"][@"FutureField"] isEqual:@"preserved"]);
    assert([store.configuration[@"System"] isEqual:networkOriginal[@"System"]]);
    assert(!networkOriginal[@"Network"][@"Transport"]);
    NSDictionary *beforeFailure = store.configuration; controller.saveFails = YES;
    toggle.on = NO; [controller tlsChanged:toggle];
    assert(toggle.on && store.configuration == beforeFailure && controller.reloads == 1);
    controller.saveFails = NO; toggle.on = NO; [controller tlsChanged:toggle];
    assert([store.configuration[@"Network"][@"Transport"] isEqual:@"native"]);
    assert([store.configuration[@"System"] isEqual:networkOriginal[@"System"]]);
    NSDictionary *privacyOriginal=store.configuration;
    toggle.on=YES;[controller networkPrivacyChanged:toggle];
    assert([store.configuration[@"Network"][@"Privacy"] isEqual:@YES]);
    for(NSString *key in privacyOriginal[@"Network"])
        assert([store.configuration[@"Network"][key] isEqual:privacyOriginal[@"Network"][key]]);
    assert([store.configuration[@"System"] isEqual:privacyOriginal[@"System"]]);
    NSDictionary *privacyBeforeFailure=store.configuration;controller.saveFails=YES;
    toggle.on=NO;[controller networkPrivacyChanged:toggle];
    assert(toggle.on && store.configuration==privacyBeforeFailure && controller.reloads == 2);
    // A stale switch can already match storage when the attempted write fails.
    toggle.on=YES; [controller networkPrivacyChanged:toggle];
    assert(toggle.on && store.configuration==privacyBeforeFailure && controller.reloads == 3);
    controller.saveFails=NO;toggle.on=NO;[controller networkPrivacyChanged:toggle];
    assert([store.configuration[@"Network"][@"Privacy"] isEqual:@NO]);
    assert(controller.reloads == 3);
    puts("fingerprint manager TLS/privacy: field preservation and rollback passed");
}
@interface FailingDefaults : NSObject
@property(nonatomic, strong) NSMutableDictionary *values;
@property(nonatomic) NSUInteger failures;
@property(nonatomic) BOOL pendingWrite;
- (BOOL)synchronize;
- (id)objectForKey:(NSString *)key;
- (void)setObject:(id)value forKey:(NSString *)key;
- (void)removeObjectForKey:(NSString *)key;
@end
@implementation FailingDefaults
- (BOOL)synchronize {
  if (self.pendingWrite && self.failures) { self.failures--; return NO; }
  self.pendingWrite = NO; return YES;
}
- (id)objectForKey:(NSString *)key { return self.values[key]; }
- (void)setObject:(id)value forKey:(NSString *)key { self.values[key] = value; self.pendingWrite = YES; }
- (void)removeObjectForKey:(NSString *)key { [self.values removeObjectForKey:key]; self.pendingWrite = YES; }
@end
@interface ElevationProtocol : NSURLProtocol @end
static BOOL failElevation;
static NSUInteger elevationLookups;
static NSDictionary *lastElevationQuery;
@implementation ElevationProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request { return [request.URL.host isEqual:@"api.open-meteo.com"]; }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
- (void)startLoading {
  elevationLookups++;
  NSMutableDictionary *query = [NSMutableDictionary new];
  for (NSURLQueryItem *item in [NSURLComponents componentsWithURL:self.request.URL resolvingAgainstBaseURL:NO].queryItems)
    query[item.name] = item.value;
  lastElevationQuery = query;
  NSData *data = [(failElevation ? @"{\"elevation\":[null]}" : @"{\"elevation\":[-5.25]}") dataUsingEncoding:NSUTF8StringEncoding];
  NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL statusCode:200 HTTPVersion:@"HTTP/1.1" headerFields:nil];
  [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
  [self.client URLProtocol:self didLoadData:data];
  [self.client URLProtocolDidFinishLoading:self];
}
- (void)stopLoading { }
@end

@implementation NSURLSessionConfiguration (ElevationFixture)
+ (NSURLSessionConfiguration *)elevationFixtureConfiguration {
  NSURLSessionConfiguration *configuration = self.defaultSessionConfiguration;
  configuration.protocolClasses = @[ElevationProtocol.class];
  return configuration;
}
@end

static NSDictionary *GPSFromFixture(NSString *json, NSDate *checkedAt) {
  NSDictionary *gps = SHDWFingerprintGPSFromResponse([json dataUsingEncoding:NSUTF8StringEncoding], checkedAt);
  return gps ? SHDWFingerprintGPSWithAltitude(gps) : nil;
}

static void verifyGPS(SHDWFingerprintStore *store, ShadowSettings *settings) {
  for(NSUInteger operation = SHDWFingerprintLockOperationRefresh; operation <= SHDWFingerprintLockOperationRefreshGPS; operation++) {
    assert(SHDWFingerprintLockAllows(NO, (SHDWFingerprintLockOperation)operation));
    assert(SHDWFingerprintLockAllows(YES, (SHDWFingerprintLockOperation)operation) ==
        (operation == SHDWFingerprintLockOperationRefreshGPS || operation == SHDWFingerprintLockOperationGPSEnabled));
  }
  assert(!SHDWFingerprintLockAllows(YES, (SHDWFingerprintLockOperation)NSUIntegerMax));
  method_exchangeImplementations(class_getClassMethod(NSURLSessionConfiguration.class, @selector(ephemeralSessionConfiguration)),
      class_getClassMethod(NSURLSessionConfiguration.class, @selector(elevationFixtureConfiguration)));
  for (NSString *invalid in @[@"{}", @"[]", @"{\"elevation\":[]}", @"{\"elevation\":[1,2]}",
       @"{\"elevation\":[null]}", @"{\"elevation\":[true]}", @"{\"elevation\":[\"5\"]}",
       @"{\"elevation\":[-99999]}", @"{\"elevation\":[10001]}"])
    assert(!SHDWFingerprintAltitudeFromResponse([invalid dataUsingEncoding:NSUTF8StringEncoding]));
  NSDate *checkedAt = [NSDate dateWithTimeIntervalSince1970:1700000000];
  NSDictionary *paris = GPSFromFixture(@"{\"success\":true,\"ip\":\"198.51.100.1\",\"latitude\":48.86,\"longitude\":2.35}", checkedAt);
  assert([paris[@"Latitude"] isEqual:@48.86] && [paris[@"Longitude"] isEqual:@2.35]);
  assert([paris[@"SourceIP"] isEqual:@"198.51.100.1"] && [paris[@"CheckedAt"] isEqual:checkedAt]);
  assert([paris[@"Altitude"] isEqual:@-5.25]);
  assert(SHDWGPSDataValid(paris));
  NSMutableDictionary *legacy = [paris mutableCopy]; [legacy removeObjectForKey:@"Altitude"];
  assert(SHDWGPSDataValid(legacy));
  NSUInteger cachedLookups = elevationLookups;
  assert(SHDWFingerprintGPSWithAltitude(paris) == paris && elevationLookups == cachedLookups);
  legacy[@"Altitude"] = @YES; assert(!SHDWGPSDataValid(legacy));
  [legacy removeObjectForKey:@"Altitude"];
  NSDictionary *boundary = GPSFromFixture(@"{\"success\":true,\"ip\":\"2001:db8::1\",\"latitude\":-90,\"longitude\":180}", checkedAt);
  assert(boundary);
  for (NSDictionary *anchor in @[boundary, GPSFromFixture(
       @"{\"success\":true,\"ip\":\"2001:db8::2\",\"latitude\":0,\"longitude\":180}", checkedAt)]) {
    NSMutableDictionary *savedSample = [anchor mutableCopy];
    savedSample[@"Altitude"] = @175.5;
    NSUInteger preparedLookups = elevationLookups;
    NSDictionary *app = @{@"Fingerprint_Config":@{@"GPS":@{@"Enabled":@YES}},
                          @"Fingerprint_Data":@{@"GPSAnchor":anchor, @"GPS":savedSample}};
    for (id invalid in @[NSNull.null, @[], @"invalid"]) {
      NSDictionary *malformed = @{@"Anchor":anchor, @"GPS":invalid};
      assert(!SHDWPreparedFingerprintGPSValid(app, malformed));
    }
    CLLocation *center = [[CLLocation alloc] initWithLatitude:[anchor[@"Latitude"] doubleValue]
                                                   longitude:[anchor[@"Longitude"] doubleValue]];
    BOOL positiveLongitude = NO, negativeLongitude = NO;
    for (int iteration = 0; iteration < 50; iteration++) {
      NSDictionary *prepared = SHDWPrepareFingerprintGPS(app);
      assert(SHDWPreparedFingerprintGPSValid(app, prepared));
      NSDictionary *sample = prepared[@"GPS"];
      assert([sample[@"Altitude"] isEqual:@175.5] && elevationLookups == preparedLookups);
      double longitude = [sample[@"Longitude"] doubleValue];
      positiveLongitude |= longitude > 0;
      negativeLongitude |= longitude < 0;
      CLLocation *location = [[CLLocation alloc] initWithLatitude:[sample[@"Latitude"] doubleValue]
                                                        longitude:longitude];
      assert([center distanceFromLocation:location] <= 6000);
    }
    assert(positiveLongitude && negativeLongitude);
  }
  for (NSString *invalid in @[
       @"not json", @"[]",
       @"{\"success\":false,\"ip\":\"198.51.100.1\",\"latitude\":48,\"longitude\":2}",
       @"{\"success\":1,\"ip\":\"198.51.100.1\",\"latitude\":48,\"longitude\":2}",
       @"{\"success\":true,\"ip\":\"not an ip\",\"latitude\":48,\"longitude\":2}",
       @"{\"success\":true,\"ip\":\"198.51.100.1\",\"latitude\":true,\"longitude\":2}",
       @"{\"success\":true,\"ip\":\"198.51.100.1\",\"latitude\":\"48\",\"longitude\":2}",
       @"{\"success\":true,\"ip\":\"198.51.100.1\",\"latitude\":91,\"longitude\":2}",
       @"{\"success\":true,\"ip\":\"198.51.100.1\",\"latitude\":48,\"longitude\":-181}"])
    assert(!GPSFromFixture(invalid, checkedAt));

  NSString *identifier = @"gps.fixture";
  NSError *error = nil;
  assert([store registerApplication:identifier error:&error]);
  NSMutableDictionary *config = [[store configurationForApplication:identifier] mutableCopy];
  assert([config[@"GPS"][@"Enabled"] isEqual:@NO]);
  [config removeObjectForKey:@"GPS"];
  assert([[SHDWFingerprintConfiguration configurationByValidating:config error:&error][@"GPS"][@"Enabled"] isEqual:@NO]);
  config[@"GPS"] = @{@"Enabled":@1};
  assert(![SHDWFingerprintConfiguration configurationByValidating:config error:&error]);
  assert([store refreshApplication:identifier error:&error]);
  assert(!gpsLookups && ![settings runtimeFingerprintDataForIdentifier:identifier][@"GPS"]);

  assert([store setLocked:NO forApplication:identifier error:&error]);
  NSDictionary *before = [settings.userDefaults dictionaryForKey:identifier];
  assert(![store setGPSEnabled:YES forApplication:identifier error:&error] && error.code == 8);
  assert(gpsLookups == 1 && [[settings.userDefaults dictionaryForKey:identifier] isEqual:before]);

  gpsFixture = paris;
  assert([store setGPSEnabled:YES forApplication:identifier error:&error]);
  assert(gpsLookups == 2);
  NSDictionary *enabled = [settings.userDefaults dictionaryForKey:identifier];
  assert([enabled[@"Fingerprint_Config"][@"GPS"][@"Enabled"] isEqual:@YES]);
  assert([enabled[@"Fingerprint_Data"][@"GPSAnchor"] isEqual:paris]);
  assert([enabled[@"Fingerprint_Data"][@"VendorIdentifier"] isEqual:before[@"Fingerprint_Data"][@"VendorIdentifier"]]);
  assert([[settings runtimeFingerprintDataForIdentifier:identifier][@"GPS"] isEqual:paris]);
  assert([store profileForBundleIdentifier:identifier] && gpsLookups == 2);

  // Ordinary refresh reuses altitude even when the elevation service is unavailable.
  NSUInteger refreshElevationLookups = elevationLookups;
  failElevation = YES;
  assert([store refreshApplication:identifier error:&error]);
  assert(elevationLookups == refreshElevationLookups);
  assert([[settings.userDefaults dictionaryForKey:identifier][@"Fingerprint_Data"][@"GPS"][@"Altitude"] isEqual:@-5.25]);
  assert([store setLocked:NO forApplication:identifier error:&error]);
  failElevation = NO;

  // Enabling a legacy record fills altitude without changing its coordinates or IP anchor.
  NSMutableDictionary *legacyRecord = [enabled mutableCopy];
  NSMutableDictionary *legacyData = [enabled[@"Fingerprint_Data"] mutableCopy];
  legacyData[@"GPS"] = legacy;
  legacyRecord[@"Fingerprint_Data"] = legacyData;
  [settings.userDefaults setObject:legacyRecord forKey:identifier];
  failElevation = YES;
  assert(![store setGPSEnabled:YES forApplication:identifier error:&error] && error.code == 8);
  assert([[settings.userDefaults dictionaryForKey:identifier] isEqual:legacyRecord]);
  failElevation = NO;
  assert([store setGPSEnabled:YES forApplication:identifier error:&error]);
  assert(gpsLookups == 2 && [[settings.userDefaults dictionaryForKey:identifier][@"Fingerprint_Data"] isEqual:enabled[@"Fingerprint_Data"]]);
  NSData *persisted = [NSPropertyListSerialization dataWithPropertyList:[settings.userDefaults dictionaryForKey:identifier]
      format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
  NSDictionary *reloaded = [NSPropertyListSerialization propertyListWithData:persisted options:0 format:NULL error:NULL];
  assert([reloaded[@"Fingerprint_Data"][@"GPS"][@"Altitude"] isEqual:@-5.25]);

  gpsFixture = nil;
  NSUInteger ordinaryElevationLookups = elevationLookups;
  CLLocation *origin = [[CLLocation alloc] initWithLatitude:48.86 longitude:2.35];
  NSDictionary *projected = nil;
  for (int iteration = 0; iteration < 50; iteration++) {
    NSDictionary *last = projected;
    assert([store refreshApplication:identifier error:&error]);
    assert(![store refreshApplication:identifier error:&error] && error.code == 6);
    projected = [settings runtimeFingerprintDataForIdentifier:identifier][@"GPS"];
    assert([projected[@"Altitude"] isEqual:@-5.25]);
    assert(elevationLookups == ordinaryElevationLookups);
    assert(projected && ![projected isEqual:last]);
    CLLocation *location = [[CLLocation alloc] initWithLatitude:[projected[@"Latitude"] doubleValue]
                                                      longitude:[projected[@"Longitude"] doubleValue]];
    assert([origin distanceFromLocation:location] <= 6000);
    assert([projected[@"SourceIP"] isEqual:paris[@"SourceIP"]]);
    assert([[settings.userDefaults dictionaryForKey:identifier][@"Fingerprint_Data"][@"GPSAnchor"] isEqual:paris]);
    assert([store setLocked:NO forApplication:identifier error:&error]);
  }
  NSDictionary *prepared = [store prepareGPSForApplication:identifier error:&error];
  assert([prepared[@"Anchor"] isEqual:paris]);
  assert([[settings runtimeFingerprintDataForIdentifier:identifier][@"GPS"] isEqual:projected]);
  NSMutableDictionary *app = [[settings.userDefaults dictionaryForKey:identifier] mutableCopy];
  NSMutableDictionary *replacement = [app[@"Fingerprint_Data"] mutableCopy];
  replacement[@"GPSAnchor"] = boundary;
  replacement[@"GPS"] = boundary;
  app[@"Fingerprint_Data"] = replacement;
  [settings.userDefaults setObject:app forKey:identifier];
  assert([settings.userDefaults synchronize]);
  assert(![store refreshApplication:identifier replaceBackedData:YES preparedGPS:prepared error:&error]);
  assert(![store lockedForApplication:identifier]);
  assert([[settings runtimeFingerprintDataForIdentifier:identifier][@"GPS"] isEqual:boundary]);

  prepared = [store prepareGPSForApplication:identifier error:&error];
  assert([prepared[@"Anchor"] isEqual:boundary]);
  assert([store refreshApplication:identifier replaceBackedData:YES preparedGPS:prepared error:&error]);
  assert([[settings runtimeFingerprintDataForIdentifier:identifier][@"GPS"] isEqual:prepared[@"GPS"]]);

  assert([store setLocked:NO forApplication:identifier error:&error]);
  assert([store setGPSEnabled:NO forApplication:identifier error:&error]);
  assert([[settings runtimeFingerprintDataForIdentifier:identifier][@"GPS"] isEqual:prepared[@"GPS"]]);
  assert([store refreshApplication:identifier error:&error]);
  assert([[settings runtimeFingerprintDataForIdentifier:identifier][@"GPS"] isEqual:prepared[@"GPS"]]);
  assert([store setLocked:NO forApplication:identifier error:&error]);
  assert([store setGPSEnabled:YES forApplication:identifier error:&error]);
  assert(gpsLookups == 2 && [[settings runtimeFingerprintDataForIdentifier:identifier][@"GPS"] isEqual:prepared[@"GPS"]]);
  assert([store removeApplication:identifier error:&error]);

  gpsFixture = paris;
  assert([store registerApplication:identifier error:&error]);
  assert([store setGPSEnabled:YES forApplication:identifier error:&error]);
  assert(gpsLookups == 3 && ![store profileForBundleIdentifier:identifier]);
  assert(![settings fingerprintDataForIdentifier:identifier]);
  assert([store setGPSEnabled:NO forApplication:identifier error:&error]);
  assert(![settings fingerprintDataForIdentifier:identifier]);
  assert([store refreshApplication:identifier error:&error]);
  assert([[store profileForBundleIdentifier:identifier][@"GPSAnchor"] isEqual:paris]);
  assert([[store profileForBundleIdentifier:identifier][@"GPS"] isEqual:paris]);
  assert([store setLocked:NO forApplication:identifier error:&error]);
  assert([store setGPSEnabled:YES forApplication:identifier error:&error] && gpsLookups == 3);
  assert([settings refreshFingerprintDataForIdentifier:identifier]);
  assert(gpsLookups == 3);
  assert(SHDWGPSSampleMatchesAnchor([store profileForBundleIdentifier:identifier][@"GPS"], paris));
  // The GPS-only action re-fetches the IP anchor and changes no other fields.
  assert([store setLocked:YES forApplication:identifier error:&error]);
  NSUInteger lookupCount;
  assert(![store refreshApplication:identifier error:&error] && error.code == 6);
  assert([store setGPSEnabled:NO forApplication:identifier error:&error]);
  assert([store setGPSEnabled:YES forApplication:identifier error:&error]);
  assert([store lockedForApplication:identifier]);
  NSDictionary *beforeGPS = [settings.userDefaults dictionaryForKey:identifier];
  gpsFixture = nil;
  assert(![store refreshGPSForApplication:identifier error:&error] && error.code == 8);
  assert([[settings.userDefaults dictionaryForKey:identifier] isEqual:beforeGPS]);
  gpsFixture = boundary; failElevation = YES;
  assert(![store refreshGPSForApplication:identifier error:&error] && error.code == 8);
  assert([[settings.userDefaults dictionaryForKey:identifier] isEqual:beforeGPS]);
  failElevation = NO;
  NSUInteger manualElevationLookups = elevationLookups;
  assert([store refreshGPSForApplication:identifier error:&error]);
  assert(elevationLookups == manualElevationLookups + 1);
  NSDictionary *afterGPS = [settings.userDefaults dictionaryForKey:identifier];
  assert([store lockedForApplication:identifier]);
  assert([afterGPS[@"Fingerprint_Data"][@"GPSAnchor"] isEqual:boundary]);
  assert(SHDWGPSSampleMatchesAnchor(afterGPS[@"Fingerprint_Data"][@"GPS"], boundary));
  assert([afterGPS[@"Fingerprint_Data"][@"GPS"][@"Altitude"] isEqual:@-5.25]);
  NSMutableDictionary *expectedGPSData = [beforeGPS[@"Fingerprint_Data"] mutableCopy];
  expectedGPSData[@"GPSAnchor"] = afterGPS[@"Fingerprint_Data"][@"GPSAnchor"];
  expectedGPSData[@"GPS"] = afterGPS[@"Fingerprint_Data"][@"GPS"];
  NSMutableDictionary *expectedGPSApp = [beforeGPS mutableCopy]; expectedGPSApp[@"Fingerprint_Data"] = expectedGPSData;
  assert([expectedGPSApp isEqual:afterGPS]);
  gpsFetchMutation = ^{ assert([store setLocked:NO forApplication:identifier error:NULL]); };
  assert(![store refreshGPSForApplication:identifier error:&error] && error.code == 8);
  assert(![store lockedForApplication:identifier]);
  assert([[settings.userDefaults dictionaryForKey:identifier][@"Fingerprint_Data"] isEqual:afterGPS[@"Fingerprint_Data"]]);
  assert([store setLocked:NO forApplication:identifier error:&error]);
  NSString *snapshot = [NSString stringWithFormat:@"%@/%@/snapshots/%@", backupFixtureRoot, identifier,
      afterGPS[@"Fingerprint_Data"][@"VendorIdentifier"]];
  assert([NSFileManager.defaultManager createDirectoryAtPath:snapshot withIntermediateDirectories:YES attributes:nil error:&error]);
  lookupCount = gpsLookups;
  assert([store refreshGPSForApplication:identifier error:&error] && gpsLookups == lookupCount + 1);
  lookupCount = gpsLookups;
  assert([NSFileManager.defaultManager removeItemAtPath:snapshot error:&error]);
  assert([store setGPSEnabled:NO forApplication:identifier error:&error]);
  assert(![store refreshGPSForApplication:identifier error:&error] && error.code == 8 && gpsLookups == lookupCount);
  assert([store removeApplication:identifier error:&error]);
  puts("fingerprint GPS: persisted altitude, bounded radius, transactional refresh and retention passed");
}

static void verifyBackedGPSFirstEnable(SHDWFingerprintStore *store, ShadowSettings *settings, BOOL initiallyLocked) {
  NSString *identifier = initiallyLocked ? @"backed.gps.first-enable.locked" : @"backed.gps.first-enable";
  NSError *error = nil;
  assert([store registerApplication:identifier error:&error]);
  assert([store refreshApplication:identifier error:&error]);
  assert([store setLocked:initiallyLocked forApplication:identifier error:&error]);
  NSDictionary *before = [settings.userDefaults dictionaryForKey:identifier];
  assert(!before[@"Fingerprint_Data"][@"GPS"] && !before[@"Fingerprint_Data"][@"GPSAnchor"]);
  NSString *snapshot = [NSString stringWithFormat:@"%@/%@/snapshots/%@", backupFixtureRoot, identifier,
      before[@"Fingerprint_Data"][@"VendorIdentifier"]];
  assert([NSFileManager.defaultManager createDirectoryAtPath:snapshot withIntermediateDirectories:YES attributes:nil error:&error]);
  NSData *archive = [NSPropertyListSerialization dataWithPropertyList:before format:NSPropertyListBinaryFormat_v1_0 options:0 error:&error];
  NSString *archivePath = [snapshot stringByAppendingPathComponent:@"fingerprint.plist"];
  assert([archive writeToFile:archivePath atomically:YES]);
  gpsFixture = nil;
  assert(![store setGPSEnabled:YES forApplication:identifier error:&error] && error.code == 8);
  assert([[settings.userDefaults dictionaryForKey:identifier] isEqual:before]);
  gpsFixture = GPSFromFixture(@"{\"success\":true,\"ip\":\"198.51.100.9\",\"latitude\":48.86,\"longitude\":2.35}", NSDate.date);
  BOOL enabled = [store setGPSEnabled:YES forApplication:identifier error:&error];
  NSCAssert(enabled, @"First GPS enable on backed fingerprint failed: %@", error.localizedDescription);
  NSDictionary *updated = [settings.userDefaults dictionaryForKey:identifier];
  assert([store lockedForApplication:identifier] == initiallyLocked);
  assert([updated[@"Fingerprint_Config"][@"GPS"][@"Enabled"] boolValue]);
  assert(SHDWGPSSampleMatchesAnchor(updated[@"Fingerprint_Data"][@"GPS"], updated[@"Fingerprint_Data"][@"GPSAnchor"]));
  NSMutableDictionary *identity = [updated[@"Fingerprint_Data"] mutableCopy];
  [identity removeObjectsForKeys:@[@"GPS", @"GPSAnchor"]];
  assert([identity isEqual:before[@"Fingerprint_Data"]]);
  assert([store setLocked:YES forApplication:identifier error:&error]);
  assert([store setGPSEnabled:NO forApplication:identifier error:&error]);
  assert([store setGPSEnabled:YES forApplication:identifier error:&error]);
  assert([store refreshGPSForApplication:identifier error:&error]);
  assert([store lockedForApplication:identifier]);
  updated = [settings.userDefaults dictionaryForKey:identifier];
  identity = [updated[@"Fingerprint_Data"] mutableCopy];
  [identity removeObjectsForKeys:@[@"GPS", @"GPSAnchor"]];
  assert([identity isEqual:before[@"Fingerprint_Data"]]);
  assert([[NSData dataWithContentsOfFile:archivePath] isEqual:archive]);
  assert(SHDWFingerprintDataIsReadOnly(identifier, updated[@"Fingerprint_Data"]));
  puts("backed GPS: first enable, locked toggle/refresh, identity and archive preservation passed");
}

int main(int argc, const char **argv) { @autoreleasepool {
  verifyManagerRowCatalog();
  verifyTLSManager();
  if (argc == 2 && !strcmp(argv[1], "--migration-write")) {
    NSUserDefaults *fixture = [[NSUserDefaults alloc] initWithSuiteName:@SHADOW_PREFS_PLIST];
    [fixture setPersistentDomain:@{
      @"migration.app":@{SHDWAppEnabledID:@YES, @"Fingerprint_Managed":@YES,
                         @"Fingerprint_Enabled":@NO, @"Fingerprint_Locked":@YES,
                         @"Fingerprint_Config":@{@"Version":@1},
                         @"Fingerprint_Data":@{@"Version":@1, @"UpdatedAt":@1234},
                         @"Obsolete_Scalar":@1},
      @"pending.app":@{@"Fingerprint_Managed":@YES, @"Fingerprint_Enabled":@YES,
                       @"Fingerprint_Locked":@YES},
      @"legacy.app":@{@"Fingerprint_Data":@{@"Version":@1}}
    } forName:@SHADOW_PREFS_PLIST];
    assert([fixture synchronize]);
    return 0;
  }
  ShadowSettings *settings = ShadowSettings.sharedInstance;
  if (argc == 2 && !strcmp(argv[1], "--migration-read")) {
    NSDictionary *app = [settings.userDefaults dictionaryForKey:@"migration.app"];
    assert([app[@"Fingerprint_Managed"] boolValue]);
    assert([app[@"Fingerprint_Enabled"] isEqual:@NO]);
    assert([app[@"Fingerprint_Locked"] isEqual:@YES]);
    assert(([app[@"Fingerprint_Config"] isEqual:@{@"Version":@1}]));
    assert(([app[@"Fingerprint_Data"] isEqual:@{@"Version":@1, @"UpdatedAt":@1234}]));
    assert(!app[@"Obsolete_Scalar"]);
    NSDictionary *pending = [settings.userDefaults dictionaryForKey:@"pending.app"];
    assert([pending[@"Fingerprint_Managed"] boolValue] &&
           [pending[@"Fingerprint_Enabled"] boolValue] && [pending[@"Fingerprint_Locked"] boolValue]);
    assert(!pending[@"Fingerprint_Data"]);
    NSDictionary *legacy = [settings.userDefaults dictionaryForKey:@"legacy.app"];
    assert(!legacy[@"Fingerprint_Enabled"] && !legacy[@"Fingerprint_Locked"]);
    assert([SHDWFingerprintStore.sharedStore enabledForApplication:@"legacy.app"]);
    assert(![SHDWFingerprintStore.sharedStore lockedForApplication:@"legacy.app"]);
    [settings reset];
    puts("fingerprint manager: fresh-process migration preserves managed/enabled/locked state and saved profiles");
    return 0;
  }
  backupFixtureRoot = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
  [settings.userDefaults removePersistentDomainForName:@SHADOW_PREFS_PLIST];
  [settings.userDefaults synchronize];
  NSUserDefaults *defaults = settings.userDefaults;
  SHDWFingerprintStore *store = SHDWFingerprintStore.sharedStore;
  NSError *error;
  assert(![store enabledForApplication:@"unregistered.app"]);
  assert(![store lockedForApplication:@"unregistered.app"]);
  assert(![store setEnabled:YES forApplication:@"unregistered.app" error:&error] && error.code == 4);
  assert(![store setLocked:YES forApplication:@"unregistered.app" error:&error] && error.code == 4);
  assert(![store profileForBundleIdentifier:@"unregistered.app"]);
  assert(![defaults objectForKey:@"unregistered.app"]);
  assert(![store deviceFingerprintForApplication:@"unregistered.app"]);
  SHDWFingerprintSnapshot *missing = [store snapshotForApplication:@"unregistered.app"];
  assert(!missing.enabled && !missing.locked && !missing.profile && !missing.displayIdentifier);
  assert([missing.configuration isEqual:[store configurationForApplication:@"unregistered.app"]]);
  assert(![defaults objectForKey:@"unregistered.app"]);
  assert(store.registeredBundleIdentifiers.count == 0);
  NSDictionary *emptyApp = @{SHDWAppEnabledID:@YES, @"Fingerprint_Data":@{}, @"Other":@42};
  [defaults setObject:emptyApp forKey:@"empty.app"];
  assert(![store profileForBundleIdentifier:@"empty.app"]);
  assert(![store deviceFingerprintForApplication:@"empty.app"]);
  assert([[defaults dictionaryForKey:@"empty.app"] isEqual:emptyApp]);
  assert(store.registeredBundleIdentifiers.count == 0);
  assert(![[settings getPreferencesForIdentifier:@"empty.app"][SHDWUniversalFingerprintID] boolValue]);
  NSDictionary *legacyApp = @{@"Fingerprint_Data":@{@"Version":@0}, @"Fingerprint_Managed":@YES};
  [defaults setObject:legacyApp forKey:@"invalid.legacy"];
  assert([[store profileForBundleIdentifier:@"invalid.legacy"] isEqual:legacyApp[@"Fingerprint_Data"]]);
  assert(![store deviceFingerprintForApplication:@"invalid.legacy"]);
  assert([[defaults dictionaryForKey:@"invalid.legacy"] isEqual:legacyApp]);
  [defaults removeObjectForKey:@"invalid.legacy"];
  NSDictionary *partial = @{@"MemoryDelta":@16384};
  [defaults setObject:@{@"Fingerprint_Data":partial} forKey:@"partial.app"];
  SHDWFingerprintSnapshot *partialSnapshot = [store snapshotForApplication:@"partial.app"];
  assert([partialSnapshot.profile isEqual:partial]);
  assert(![SHDWFingerprintStore deviceFingerprintForData:partial]);
  assert(![store deviceFingerprintForApplication:@"partial.app"]);
  assert(!partialSnapshot.displayIdentifier);
  [defaults removeObjectForKey:@"partial.app"];
  [defaults setObject:@{SHDWAppEnabledID:@YES, @"Unrelated":@"keep"} forKey:@"enabled.only"];
  assert(![[settings getPreferencesForIdentifier:@"enabled.only"][SHDWUniversalFingerprintID] boolValue]);
  [defaults setObject:@{SHDWAppDisabledID:@YES, SHDWDetectorAggressiveID:@YES, @"Other":@42} forKey:@"b.app"];
  assert([store registerApplication:@"b.app" error:&error]);
  assert([defaults dictionaryForKey:@"b.app"][@"Fingerprint_Config"][@"Network"][@"Privacy"]==(__bridge id)kCFBooleanTrue);
  assert([store enabledForApplication:@"b.app"]);
  assert(![store lockedForApplication:@"b.app"]);
  assert([[defaults dictionaryForKey:@"b.app"][@"Fingerprint_Enabled"] boolValue]);
  assert(![[defaults dictionaryForKey:@"b.app"][@"Fingerprint_Locked"] boolValue]);
  assert(![store profileForBundleIdentifier:@"b.app"]);
  assert(![store deviceFingerprintForApplication:@"b.app"]);
  assert([[settings getPreferencesForIdentifier:@"b.app"][SHDWUniversalFingerprintID] boolValue]);
  assert(![settings storedFingerprintVendorIdentifierForIdentifier:@"b.app"]);
  assert(![settings runtimeFingerprintDataForIdentifier:@"b.app"]);
  assert([[defaults dictionaryForKey:@"b.app"][@"Fingerprint_Managed"] boolValue]);
  assert(![defaults dictionaryForKey:@"b.app"][@"Fingerprint_Data"]);
  assert([store refreshApplication:@"b.app" error:&error]);
  assert([store lockedForApplication:@"b.app"]);
  SHDWFingerprintSnapshot *savedState = [store snapshotForApplication:@"b.app"];
  assert(savedState.enabled && savedState.locked);
  assert([savedState.profile isEqual:[store profileForBundleIdentifier:@"b.app"]]);
  assert([savedState.displayIdentifier isEqual:[store deviceFingerprintForApplication:@"b.app"]]);
  assert([savedState.configuration isEqual:[store configurationForApplication:@"b.app"]]);
  NSDictionary *autoLocked = [[defaults dictionaryForKey:@"b.app"] copy];
  assert(![store refreshApplication:@"b.app" error:&error] && error.code == 6);
  assert([[defaults dictionaryForKey:@"b.app"] isEqual:autoLocked]);
  NSDictionary *first = [store profileForBundleIdentifier:@"b.app"];
  assert(first[@"VendorIdentifier"] && first[@"BootSessionUUID"]);
  assert([first[@"UpdatedAt"] isKindOfClass:NSNumber.class]);
  assert([first[@"UpdatedAt"] doubleValue] > 0 && [first[@"UpdatedAt"] doubleValue] <= NSDate.date.timeIntervalSince1970);
  assert([[store profileForBundleIdentifier:@"b.app"][@"UpdatedAt"] isEqual:first[@"UpdatedAt"]]);
  assert([defaults dictionaryForKey:@"b.app"][@"App_Disabled"] == nil);
  assert([[defaults dictionaryForKey:@"b.app"][@"Other"] isEqual:@42]);
  assert([store aggressiveForApplication:@"b.app"]);
  assert([[settings getPreferencesForIdentifier:@"b.app"][SHDWUniversalFingerprintID] boolValue]);
  assert([store registerApplication:@"a.app" error:&error]);
  assert(![store profileForBundleIdentifier:@"a.app"]);
  assert([store refreshApplication:@"a.app" error:&error]);
  assert([store lockedForApplication:@"a.app"]);
  assert(([store.registeredBundleIdentifiers isEqual:@[@"a.app", @"b.app"]]));
  assert([store registerApplication:@"b.app" error:&error]);
  assert([[store profileForBundleIdentifier:@"b.app"] isEqual:first]);
  NSString *identifier = [store deviceFingerprintForApplication:@"b.app"];
  assert(identifier.length == 64 && [identifier isEqual:[store deviceFingerprintForApplication:@"b.app"]]);
  assert([settings isValidFingerprintData:first]);
  assert([identifier isEqual:[SHDWFingerprintStore deviceFingerprintForData:first]]);
  assert(![settings isValidFingerprintData:@{@"Version":@1}]);
  assert(![SHDWFingerprintStore deviceFingerprintForData:@{@"Version":@1}]);
  NSMutableDictionary *timeChanged = [first mutableCopy];
  timeChanged[@"NativeBootTimestamp"] = @100;
  timeChanged[@"BootTimeOffset"] = @500;
  timeChanged[@"BootSessionUUID"] = NSUUID.UUID.UUIDString;
  timeChanged[@"VendorIdentifier"] = NSUUID.UUID.UUIDString;
  timeChanged[@"InterfaceSeed"] = [NSMutableData dataWithLength:32];
  assert([identifier isEqual:[SHDWFingerprintProfile displayIdentifierForData:timeChanged]]);
  timeChanged[@"MemoryDelta"] = @([first[@"MemoryDelta"] longLongValue] + 16384);
  assert(![identifier isEqual:[SHDWFingerprintProfile displayIdentifierForData:timeChanged]]);
  NSDictionary *a = [store profileForBundleIdentifier:@"a.app"];
  NSDictionary *otherApp = [[defaults dictionaryForKey:@"a.app"] copy];
  NSDictionary *beforeShadowToggle = [[defaults dictionaryForKey:@"b.app"] copy];
  assert([store shadowEnabledForApplication:@"b.app"]);
  assert([store setShadowEnabled:NO forApplication:@"b.app" error:&error]);
  assert(![store shadowEnabledForApplication:@"b.app"]);
  assert(![[settings getPreferencesForIdentifier:@"b.app"][SHDWUniversalFingerprintID] boolValue]);
  NSMutableDictionary *expectedShadowOff = [beforeShadowToggle mutableCopy];
  expectedShadowOff[SHDWAppEnabledID] = @NO;
  assert([[defaults dictionaryForKey:@"b.app"] isEqual:expectedShadowOff]);
  assert([store setShadowEnabled:YES forApplication:@"b.app" error:&error]);
  assert([[defaults dictionaryForKey:@"b.app"] isEqual:beforeShadowToggle]);
  assert([[defaults dictionaryForKey:@"a.app"] isEqual:otherApp]);
  NSDictionary *profileSnapshot = [first copy];
  assert([store setEnabled:NO forApplication:@"b.app" error:&error]);
  assert(![store enabledForApplication:@"b.app"]);
  assert(![[settings getPreferencesForIdentifier:@"b.app"][SHDWUniversalFingerprintID] boolValue]);
  assert(![store refreshApplication:@"b.app" error:&error] && error.code == 5);
  assert(![settings refreshFingerprintDataForIdentifier:@"b.app"]);
  NSDictionary *blockedApplication = [[defaults dictionaryForKey:@"b.app"] copy];
  assert([settings fingerprintDataForIdentifier:@"b.app"]);
  assert([[defaults dictionaryForKey:@"b.app"] isEqual:blockedApplication]);
  assert([[store profileForBundleIdentifier:@"b.app"] isEqual:first]);
  assert([[store profileForBundleIdentifier:@"b.app"][@"UpdatedAt"] isEqual:first[@"UpdatedAt"]]);
  assert([store registerApplication:@"b.app" error:&error]);
  assert(![store enabledForApplication:@"b.app"]);
  assert([store setEnabled:YES forApplication:@"b.app" error:&error]);
  assert([store enabledForApplication:@"b.app"]);
  assert([[settings getPreferencesForIdentifier:@"b.app"][SHDWUniversalFingerprintID] boolValue]);
  assert([[store profileForBundleIdentifier:@"b.app"] isEqual:first]);
  assert([store setLocked:YES forApplication:@"b.app" error:&error]);
  assert([store lockedForApplication:@"b.app"]);
  assert([[settings getPreferencesForIdentifier:@"b.app"][SHDWUniversalFingerprintID] boolValue]);
  assert(![store refreshApplication:@"b.app" error:&error] && error.code == 6);
  assert(![settings refreshFingerprintDataForIdentifier:@"b.app"]);
  assert([store registerApplication:@"b.app" error:&error]);
  assert([store lockedForApplication:@"b.app"]);
  assert([[store profileForBundleIdentifier:@"b.app"] isEqual:first]);
  assert([profileSnapshot isEqual:[store profileForBundleIdentifier:@"b.app"]]);
  assert([[defaults dictionaryForKey:@"a.app"] isEqual:otherApp]);
  NSDictionary *lockedBefore = [[defaults dictionaryForKey:@"b.app"] copy];
  assert([settings fingerprintDataForIdentifier:@"b.app"]);
  assert([[defaults dictionaryForKey:@"b.app"] isEqual:lockedBefore]);
  assert([store setLocked:NO forApplication:@"b.app" error:&error]);
  assert(![store lockedForApplication:@"b.app"]);
  assert([[store profileForBundleIdentifier:@"b.app"] isEqual:first]);
  assert([store refreshApplication:@"b.app" error:&error]);
  NSDictionary *fresh = [store profileForBundleIdentifier:@"b.app"];
  assert([savedState.profile isEqual:first]);
  assert([[store snapshotForApplication:@"b.app"].profile isEqual:fresh]);
  assert([store lockedForApplication:@"b.app"]);
  assert(![first[@"VendorIdentifier"] isEqual:fresh[@"VendorIdentifier"]]);
  assert([fresh[@"UpdatedAt"] doubleValue] > [first[@"UpdatedAt"] doubleValue]);
  assert([[store deviceFingerprintForApplication:@"b.app"]
      isEqual:[SHDWFingerprintProfile stableFingerprintForInputs:SHDWFingerprintInputsForData(fresh)]]);
  assert([[store profileForBundleIdentifier:@"a.app"] isEqual:a]);
  assert([store setAggressive:NO forApplication:@"b.app" error:&error]);
  assert(![store aggressiveForApplication:@"b.app"]);
  NSDictionary *beforeLockedRemoval = [[defaults dictionaryForKey:@"b.app"] copy];
  assert(![store removeApplication:@"b.app" error:&error] && error.code == 6);
  assert([[defaults dictionaryForKey:@"b.app"] isEqual:beforeLockedRemoval]);
  assert([store setLocked:NO forApplication:@"b.app" error:&error]);
  assert([store removeApplication:@"b.app" error:&error]);
  assert(![store profileForBundleIdentifier:@"b.app"]);
  NSDictionary *remaining = [defaults dictionaryForKey:@"b.app"];
  assert([remaining[SHDWAppEnabledID] boolValue] && [remaining[@"Other"] isEqual:@42]);
  for (NSString *key in @[@"Fingerprint_Data", @"Fingerprint_Managed", @"Fingerprint_Enabled", @"Fingerprint_Locked"])
    assert(!remaining[key]);
  assert(![store enabledForApplication:@"b.app"] && ![store lockedForApplication:@"b.app"]);
  assert(![[settings getPreferencesForIdentifier:@"b.app"][SHDWUniversalFingerprintID] boolValue]);
  assert(([store.registeredBundleIdentifiers isEqual:@[@"a.app"]]));
  assert(![store refreshApplication:@"b.app" error:&error] && error.code == 4);
  assert([store removeApplication:@"missing.app" error:&error]);
  assert(![defaults objectForKey:@"missing.app"]);
  assert(![store registerApplication:@"bad app" error:&error] && error.code == 1);
  [defaults setObject:@{SHDWAppEnabledID:@NO, @"Fingerprint_Data":a} forKey:@"disabled.app"];
  NSDictionary *legacyBefore = [[defaults dictionaryForKey:@"disabled.app"] copy];
  assert([store enabledForApplication:@"disabled.app"] && ![store lockedForApplication:@"disabled.app"]);
  assert([[defaults dictionaryForKey:@"disabled.app"] isEqual:legacyBefore]);
  assert(![[settings getPreferencesForIdentifier:@"disabled.app"][SHDWUniversalFingerprintID] boolValue]);
  assert([store registerApplication:@"pending.app" error:&error]);
  assert([store setLocked:YES forApplication:@"pending.app" error:&error]);
  NSDictionary *pending = [[defaults dictionaryForKey:@"pending.app"] copy];
  assert(![store refreshApplication:@"pending.app" error:&error] && error.code == 6);
  assert(![settings refreshFingerprintDataForIdentifier:@"pending.app"]);
  assert(![settings fingerprintDataForIdentifier:@"pending.app"]);
  assert(![store profileForBundleIdentifier:@"pending.app"]);
  assert([[defaults dictionaryForKey:@"pending.app"] isEqual:pending]);
  assert(![store removeApplication:@"pending.app" error:&error] && error.code == 6);
  assert([store setLocked:NO forApplication:@"pending.app" error:&error]);
  assert([store removeApplication:@"pending.app" error:&error]);
  NSDictionary *corruptLocked = @{@"Fingerprint_Managed":@YES, @"Fingerprint_Locked":@YES,
                                @"Fingerprint_Data":@{@"Version":@0}};
  [defaults setObject:corruptLocked forKey:@"corrupt.locked"];
  assert(![settings fingerprintDataForIdentifier:@"corrupt.locked"]);
  assert([[defaults dictionaryForKey:@"corrupt.locked"] isEqual:corruptLocked]);
  FailingDefaults *failure = [FailingDefaults new];
  failure.values = [NSMutableDictionary new];
  [settings setValue:failure forKey:@"userDefaults"];
  // The initial synchronize consumes one failure, and the write consumes the second.
  failure.failures = 2;
  assert(![store registerApplication:@"failed.new" error:&error]);
  assert(!failure.values[@"failed.new"]);
  NSDictionary *before = @{SHDWAppEnabledID:@NO, @"Other":@42, @"Fingerprint_Data":a};
  failure.values[@"failed.existing"] = before;
  failure.failures = 2;
  assert(![store registerApplication:@"failed.existing" error:&error]);
  assert([failure.values[@"failed.existing"] isEqual:before]);
  failure.failures = 3;
  assert(![store refreshApplication:@"failed.existing" error:&error]);
  assert([failure.values[@"failed.existing"] isEqual:before]);
  failure.failures = 2;
  assert(![store removeApplication:@"failed.existing" error:&error]);
  assert([failure.values[@"failed.existing"] isEqual:before]);
  failure.failures = 2;
  assert(![store setEnabled:NO forApplication:@"failed.existing" error:&error] && error.code == 3);
  assert([failure.values[@"failed.existing"] isEqual:before]);
  failure.failures = 2;
  assert(![store setLocked:YES forApplication:@"failed.existing" error:&error] && error.code == 3);
  assert([failure.values[@"failed.existing"] isEqual:before]);
  failure.failures = 2;
  assert(![store setShadowEnabled:YES forApplication:@"failed.existing" error:&error] && error.code == 3);
  assert([failure.values[@"failed.existing"] isEqual:before]);
  failure.failures = 2;
  assert(![store setConfiguration:SHDWFingerprintConfiguration.defaultConfiguration forApplication:@"failed.existing" error:&error] && error.code == 3);
  assert([failure.values[@"failed.existing"] isEqual:before]);
  [settings setValue:defaults forKey:@"userDefaults"];
  NSMutableDictionary *legacyConfig=[SHDWFingerprintConfiguration.defaultConfiguration mutableCopy];
  NSMutableDictionary *legacyNetwork=[legacyConfig[@"Network"] mutableCopy];
  [legacyNetwork removeObjectForKey:@"Privacy"];legacyConfig[@"Network"]=legacyNetwork;
  NSDictionary *legacyRecord=@{@"Fingerprint_Managed":@YES,@"Fingerprint_Enabled":@YES,
      @"Fingerprint_Config":legacyConfig,@"Fingerprint_Data":a,@"Other":@42};
  [defaults setObject:legacyRecord forKey:@"privacy.legacy"];
  assert(![SHDWFingerprintConfiguration usesNetworkPrivacyForConfiguration:[store configurationForApplication:@"privacy.legacy"]]);
  assert([[defaults dictionaryForKey:@"privacy.legacy"] isEqual:legacyRecord]);
  assert([store registerApplication:@"privacy.legacy" error:&error]);
  assert(![defaults dictionaryForKey:@"privacy.legacy"][@"Fingerprint_Config"][@"Network"][@"Privacy"]);
  NSMutableDictionary *ordinarySave=[[store configurationForApplication:@"privacy.legacy"] mutableCopy];
  ordinarySave[@"Advertising"]=@{@"Mode":@"system"};
  assert([store setConfiguration:ordinarySave forApplication:@"privacy.legacy" error:&error]);
  assert(![defaults dictionaryForKey:@"privacy.legacy"][@"Fingerprint_Config"][@"Network"][@"Privacy"]);
  assert(![SHDWFingerprintConfiguration usesNetworkPrivacyForConfiguration:[store configurationForApplication:@"privacy.legacy"]]);
  assert([[defaults dictionaryForKey:@"privacy.legacy"][@"Fingerprint_Data"] isEqual:a]);
  NSMutableDictionary *enablePrivacy=[[store configurationForApplication:@"privacy.legacy"] mutableCopy];
  NSMutableDictionary *enableNetwork=[enablePrivacy[@"Network"] mutableCopy];
  enableNetwork[@"Privacy"]=@YES;enablePrivacy[@"Network"]=enableNetwork;
  assert([store setConfiguration:enablePrivacy forApplication:@"privacy.legacy" error:&error]);
  assert([SHDWFingerprintConfiguration usesNetworkPrivacyForConfiguration:[store configurationForApplication:@"privacy.legacy"]]);
  assert([store setLocked:YES forApplication:@"privacy.legacy" error:&error]);
  assert(![store setConfiguration:ordinarySave forApplication:@"privacy.legacy" error:&error] && error.code==6);
  assert([SHDWFingerprintConfiguration usesNetworkPrivacyForConfiguration:[store configurationForApplication:@"privacy.legacy"]]);
  for(id stored in @[NSNull.null,@{@"Version":@999},@{@"Network":@{@"Privacy":@YES}}]) {
    NSMutableDictionary *record=[@{@"Fingerprint_Managed":@YES,@"Fingerprint_Enabled":@YES} mutableCopy];
    if(stored!=NSNull.null)record[@"Fingerprint_Config"]=stored;
    [defaults setObject:record forKey:@"privacy.fallback"];
    NSDictionary *before=[defaults dictionaryForKey:@"privacy.fallback"];
    assert(![SHDWFingerprintConfiguration usesNetworkPrivacyForConfiguration:[store configurationForApplication:@"privacy.fallback"]]);
    assert([[defaults dictionaryForKey:@"privacy.fallback"] isEqual:before]);
  }
  NSDictionary *resetProtected = @{@"Fingerprint_Data":a, @"Fingerprint_Managed":@YES,
      @"Fingerprint_Enabled":@NO, @"Fingerprint_Locked":@YES, @"Fingerprint_Future":@"keep", @"UnrelatedPayload":@[@1,@2]};
  NSMutableDictionary *resetConfigured=[resetProtected mutableCopy];
  resetConfigured[SHDWAppEnabledID]=@YES;resetConfigured[SHDWDetectorAggressiveID]=@YES;
  [defaults setObject:resetConfigured forKey:@"reset.protected"];
  [defaults setObject:@{SHDWAppEnabledID:@YES} forKey:@"reset.configonly"];
  [defaults setBool:YES forKey:SHDWSingleToggleMigrationID];
  [defaults setBool:YES forKey:SHDWGlobalEnabledID];
  [defaults setBool:YES forKey:SHDWDetectorAggressiveID];
  [settings reset];
  assert([[defaults dictionaryForKey:@"reset.protected"] isEqual:resetProtected]);
  assert([[defaults dictionaryForKey:@"reset.configonly"] isEqual:@{}]);
  assert(![defaults objectForKey:SHDWGlobalEnabledID] && ![defaults objectForKey:SHDWDetectorAggressiveID]);
  assert([[store profileForBundleIdentifier:@"a.app"] isEqual:a]);
  assert([store lockedForApplication:@"a.app"]);
  assert([defaults boolForKey:SHDWSingleToggleMigrationID]);
  assert([SHDWFingerprintConfiguration.defaultConfiguration[@"System"][@"Mode"] isEqual:@"profile"]);
  assert([SHDWFingerprintConfiguration.defaultConfiguration[@"System"][@"ProfileID"] isEqual:@"iphone14-5_ios18.7.8_22H352"]);
  assert(SHDWFingerprintConfiguration.systemProfilesForCurrentDevice.count == 25);
  NSMutableDictionary *ios1872 = [SHDWFingerprintConfiguration.defaultConfiguration mutableCopy];
  ios1872[@"System"] = @{@"Mode":@"profile", @"ProfileID":@"iphone14-5_ios18.7.2_22H124"};
  assert([SHDWFingerprintConfiguration configurationByValidating:ios1872 error:NULL]);
  NSDictionary *resolved1872 = [SHDWFingerprintConfiguration resolvedSystemForConfiguration:ios1872];
  assert([resolved1872[@"Version"] isEqual:@"18.7.2"] && [resolved1872[@"Build"] isEqual:@"22H124"]);
  NSMutableDictionary *ios184 = [SHDWFingerprintConfiguration.defaultConfiguration mutableCopy];
  ios184[@"System"] = @{@"Mode":@"profile", @"ProfileID":@"iphone14-5_ios18.4_22E240"};
  assert([SHDWFingerprintConfiguration configurationByValidating:ios184 error:NULL]);
  NSDictionary *resolved184 = [SHDWFingerprintConfiguration resolvedSystemForConfiguration:ios184];
  assert([resolved184[@"Version"] isEqual:@"18.4"] && [resolved184[@"Build"] isEqual:@"22E240"]);
  assert([resolved184[@"Darwin"] isEqual:@"24.4.0"] && [resolved184[@"CFNetwork"] isEqual:@"3826.500.111.2.2"]);
  assert([ios184[@"Network"] isEqual:SHDWFingerprintConfiguration.defaultConfiguration[@"Network"]]);
  NSMutableDictionary *ios1672 = [SHDWFingerprintConfiguration.defaultConfiguration mutableCopy];
  ios1672[@"System"] = @{@"Mode":@"profile", @"ProfileID":@"iphone14-5_ios16.7.2_20H115"};
  assert([SHDWFingerprintConfiguration configurationByValidating:ios1672 error:NULL]);
  NSDictionary *resolved1672 = [SHDWFingerprintConfiguration resolvedSystemForConfiguration:ios1672];
  assert([resolved1672[@"Version"] isEqual:@"16.7.2"] && [resolved1672[@"Build"] isEqual:@"20H115"]);
  assert([resolved1672[@"Darwin"] isEqual:@"22.6.0"] && [resolved1672[@"CFNetwork"] isEqual:@"1410.0.3"]);
  assert([ios1672[@"Network"] isEqual:SHDWFingerprintConfiguration.defaultConfiguration[@"Network"]]);
  NSMutableDictionary *ios1631 = [SHDWFingerprintConfiguration.defaultConfiguration mutableCopy];
  ios1631[@"System"] = @{@"Mode":@"profile", @"ProfileID":@"iphone14-5_ios16.3.1_20D67"};
  assert([SHDWFingerprintConfiguration configurationByValidating:ios1631 error:NULL]);
  NSDictionary *resolved1631 = [SHDWFingerprintConfiguration resolvedSystemForConfiguration:ios1631];
  assert([resolved1631[@"Version"] isEqual:@"16.3.1"] && [resolved1631[@"Build"] isEqual:@"20D67"]);
  assert([resolved1631[@"Darwin"] isEqual:@"22.3.0"] && [resolved1631[@"CFNetwork"] isEqual:@"1404.0.5"]);
  assert([ios1631[@"Network"] isEqual:SHDWFingerprintConfiguration.defaultConfiguration[@"Network"]]);
  NSDictionary *latestSeriesBuilds = @{
      @"16.0.3":@"20A392", @"16.1":@"20B82", @"16.1.1":@"20B101", @"16.1.2":@"20B110",
      @"16.2":@"20C65", @"16.3":@"20D47", @"16.3.1":@"20D67",
      @"16.4":@"20E247", @"16.4.1":@"20E252", @"16.5.1":@"20F75", @"16.6.1":@"20G81", @"16.7.2":@"20H115",
      @"17.0.3":@"21A360", @"17.1.2":@"21B101", @"17.2.1":@"21C66", @"17.3.1":@"21D61",
      @"17.4.1":@"21E236", @"17.5.1":@"21F90", @"17.6.1":@"21G101", @"17.7.2":@"21H221"};
  NSMutableSet *availableSeries = [NSMutableSet new];
  for (NSDictionary *profile in SHDWFingerprintConfiguration.systemProfilesForCurrentDevice) {
      if ([profile[@"Version"] hasPrefix:@"16."] || [profile[@"Version"] hasPrefix:@"17."]) {
          assert(![availableSeries containsObject:profile[@"Version"]]);
          [availableSeries addObject:profile[@"Version"]];
      }
  }
  assert([availableSeries isEqual:[NSSet setWithArray:latestSeriesBuilds.allKeys]]);
  for (NSString *version in latestSeriesBuilds) {
      NSMutableDictionary *selected = [SHDWFingerprintConfiguration.defaultConfiguration mutableCopy];
      NSString *identifier = [NSString stringWithFormat:@"iphone14-5_ios%@_%@", version, latestSeriesBuilds[version]];
      selected[@"System"] = @{@"Mode":@"profile", @"ProfileID":identifier};
      assert([SHDWFingerprintConfiguration configurationByValidating:selected error:NULL]);
      NSDictionary *resolved = [SHDWFingerprintConfiguration resolvedSystemForConfiguration:selected];
      assert([resolved[@"Version"] isEqual:version] && [resolved[@"Build"] isEqual:latestSeriesBuilds[version]]);
      assert([resolved[@"Kernel"] containsString:@"/RELEASE_ARM64_T8110"] && [resolved[@"CFNetwork"] length]);
      assert([selected[@"Network"] isEqual:SHDWFingerprintConfiguration.defaultConfiguration[@"Network"]]);
      managerProductType = "iPhone10,3";
      assert(![SHDWFingerprintConfiguration configurationByValidating:selected error:NULL]);
      managerProductType = "iPhone14,5";
  }
  managerProductType = "iPhone10,3";
  assert(![SHDWFingerprintConfiguration configurationByValidating:ios1631 error:NULL]);
  assert(![SHDWFingerprintConfiguration configurationByValidating:ios1672 error:NULL]);
  assert(![SHDWFingerprintConfiguration configurationByValidating:ios184 error:NULL]);
  assert(![SHDWFingerprintConfiguration configurationByValidating:ios1872 error:NULL]);
  for (NSString *product in @[@"iPhone10,3", @"iPhone10,6"]) {
    managerProductType = product.UTF8String;
    NSMutableDictionary *selected = [SHDWFingerprintConfiguration.defaultConfiguration mutableCopy];
    assert([selected[@"System"][@"Mode"] isEqual:@"native"]);
    assert(SHDWFingerprintConfiguration.systemProfilesForCurrentDevice.count == 2);
    for (NSDictionary *profile in SHDWFingerprintConfiguration.systemProfilesForCurrentDevice) {
      selected[@"System"] = @{@"Mode":@"profile", @"ProfileID":profile[@"ID"]};
      assert([SHDWFingerprintConfiguration configurationByValidating:selected error:NULL]);
      NSDictionary *resolved = [SHDWFingerprintConfiguration resolvedSystemForConfiguration:selected];
      NSDictionary *expectedBuilds = @{@"16.7.12":@"20H364", @"16.7.16":@"20H392"};
      assert(expectedBuilds[resolved[@"Version"]] && [resolved[@"Build"] isEqual:expectedBuilds[resolved[@"Version"]]]);
      assert([resolved[@"Darwin"] isEqual:@"22.6.0"] && [resolved[@"Kernel"] containsString:@"xnu-8796.142.1.703.8~1/RELEASE_ARM64_T8015"]);
      managerProductType = "iPhone9,2";
      assert(![SHDWFingerprintConfiguration configurationByValidating:selected error:NULL]);
      managerProductType = product.UTF8String;
    }
  }
  NSDictionary *iphone11Builds = @{@"18.4":@"22E240",@"18.7.1":@"22H31",@"18.7.2":@"22H124",@"18.7.8":@"22H352",@"16.3.1":@"20D67",@"18.1.1":@"22B91"};
  for (NSString *product in @[@"iPhone12,1", @"iPhone12,3"]) {
    managerProductType = product.UTF8String;
    assert([SHDWFingerprintConfiguration.defaultConfiguration[@"System"][@"Mode"] isEqual:@"native"]);
    assert(SHDWFingerprintConfiguration.systemProfilesForCurrentDevice.count == 6);
    for (NSDictionary *profile in SHDWFingerprintConfiguration.systemProfilesForCurrentDevice) {
      NSMutableDictionary *selected = [SHDWFingerprintConfiguration.defaultConfiguration mutableCopy];
      selected[@"System"] = @{@"Mode":@"profile",@"ProfileID":profile[@"ID"]};
      assert([SHDWFingerprintConfiguration configurationByValidating:selected error:NULL]);
      NSDictionary *resolved = [SHDWFingerprintConfiguration resolvedSystemForConfiguration:selected];
      assert([profile[@"ID"] hasPrefix:@"iphone12-1_ios"]);
      assert([resolved[@"Build"] isEqual:iphone11Builds[resolved[@"Version"]]]);
      assert([resolved[@"Kernel"] hasSuffix:@"/RELEASE_ARM64_T8030"] && [resolved[@"CFNetwork"] length]);
      if ([resolved[@"Version"] isEqual:@"18.1.1"]) {
        assert([resolved[@"Darwin"] isEqual:@"24.1.0"] && [resolved[@"CFNetwork"] isEqual:@"1568.200.51"]);
      }
      managerProductType = "iPhone14,5";
      assert(![SHDWFingerprintConfiguration configurationByValidating:selected error:NULL]);
      managerProductType = product.UTF8String;
    }
  }
  managerProductType = "iPhone12,1";
  assert(![SHDWFingerprintConfiguration configurationByValidating:ios184 error:NULL]);
  for (NSString *product in @[@"iPhone9,2", @"iPhone9,4", @"iPhone13,2", @"iPhone15,2", @"unknown"]) {
    managerProductType = product.UTF8String;
    assert([SHDWFingerprintConfiguration.defaultConfiguration[@"System"][@"Mode"] isEqual:@"native"]);
    assert(SHDWFingerprintConfiguration.systemProfilesForCurrentDevice.count == 0);
  }
  managerProductType = "iPhone9,2";
  NSDictionary *configuration = SHDWFingerprintConfiguration.defaultConfiguration;
  assert([configuration[@"System"][@"Mode"] isEqual:@"native"]);
  NSDictionary *resolvedNative = [SHDWFingerprintConfiguration resolvedSystemForConfiguration:configuration];
  assert([resolvedNative[@"Version"] isEqual:@"15.8.8"]);
  assert([resolvedNative[@"Build"] isEqual:@"19H440"]);
  assert([resolvedNative[@"Darwin"] isEqual:@"21.6.0"]);
  assert([resolvedNative[@"Kernel"] isEqual:@"native-kernel-from-sysctl"]);
  managerFailVersionQueries = YES;
  NSDictionary *fallbackNative = [SHDWFingerprintConfiguration resolvedSystemForConfiguration:configuration];
  NSOperatingSystemVersion nativeHostVersion = NSProcessInfo.processInfo.operatingSystemVersion;
  NSString *nativeHostString = [NSString stringWithFormat:@"%ld.%ld.%ld", (long)nativeHostVersion.majorVersion,
     (long)nativeHostVersion.minorVersion, (long)nativeHostVersion.patchVersion];
  assert([fallbackNative[@"Version"] isEqual:nativeHostString]);
  assert(!fallbackNative[@"Build"] && !fallbackNative[@"Darwin"] && !fallbackNative[@"Kernel"]);
  managerFailVersionQueries = NO;
  managerProductType = "iPhone14,5";
  NSDictionary *resolvedProfile = [SHDWFingerprintConfiguration resolvedSystemForConfiguration:SHDWFingerprintConfiguration.defaultConfiguration];
  assert([resolvedProfile[@"Version"] isEqual:@"18.7.8"] && [resolvedProfile[@"Build"] isEqual:@"22H352"]);
  assert(resolvedProfile == [SHDWFingerprintConfiguration systemProfileForConfiguration:SHDWFingerprintConfiguration.defaultConfiguration]);
  assert(!configuration[@"WebKit"]);
  assert([configuration[@"Network"][@"Transport"] isEqual:@"auto"]);
  assert([SHDWFingerprintConfiguration usesCurlTransportForConfiguration:configuration]);
  assert([SHDWFingerprintConfiguration usesCurlTransportForConfiguration:@{@"Network":@{}}]);
  assert(![SHDWFingerprintConfiguration usesCurlTransportForConfiguration:@{@"Network":@{@"Transport":@"native"}}]);
  assert([configuration[@"Receipts"][@"InterceptEnabled"] boolValue]);
  assert(([configuration[@"Network"][@"RadioTechnologies"] isEqual:@[@"4g",@"5g"]]));
  [defaults setObject:@{@"Fingerprint_Managed":@YES, @"Fingerprint_Data":a} forKey:@"config.legacy"];
  NSDictionary *legacyConfigurationBefore = [defaults dictionaryForKey:@"config.legacy"];
  NSMutableDictionary *legacyDefault=[SHDWFingerprintConfiguration.defaultConfiguration mutableCopy];
  NSMutableDictionary *legacyDefaultNetwork=[legacyDefault[@"Network"] mutableCopy];
  legacyDefaultNetwork[@"Privacy"]=@NO;legacyDefault[@"Network"]=legacyDefaultNetwork;
  assert([[store configurationForApplication:@"config.legacy"] isEqual:legacyDefault]);
  assert([[defaults dictionaryForKey:@"config.legacy"] isEqual:legacyConfigurationBefore]);
  assert([store registerApplication:@"config.new" error:&error]);
  NSDictionary *registeredConfig = [defaults dictionaryForKey:@"config.new"][@"Fingerprint_Config"];
  assert([registeredConfig[@"UpdatedAt"] doubleValue] > 0);
  assert([registeredConfig[@"Network"][@"Privacy"] isEqual:@YES]);
  assert(![store profileForBundleIdentifier:@"config.new"]);
  NSMutableDictionary *chosen = [configuration mutableCopy];
  chosen[@"Network"] = @{@"RadioTechnologies":@[], @"Transport":@"auto"};
  chosen[@"Receipts"] = @{@"InterceptEnabled":@NO};
  assert([store setEnabled:NO forApplication:@"config.legacy" error:&error]);
  assert([store setConfiguration:chosen forApplication:@"config.legacy" error:&error]);
  assert([[store profileForBundleIdentifier:@"config.legacy"] isEqual:a]);
  NSDictionary *savedConfig = [store configurationForApplication:@"config.legacy"];
  assert([savedConfig[@"UpdatedAt"] doubleValue] > 0);
  assert([savedConfig[@"Network"][@"RadioTechnologies"] count] == 0);
  assert([SHDWFingerprintConfiguration usesCurlTransportForConfiguration:savedConfig]);
  assert(![savedConfig[@"Receipts"][@"InterceptEnabled"] boolValue]);
  assert(!savedConfig[@"WebKit"]);
  for (id retired in @[@{}, @{@"OverrideUserAgent":@YES}, @{@"OverrideUserAgent":@NO}, @"obsolete"]) {
    NSMutableDictionary *restored = [chosen mutableCopy];
    restored[@"WebKit"] = retired;
    restored[@"Localization"] = @{@"Region":@"US", @"Language":@"en", @"TimeZone":@"America/New_York"};
    NSMutableDictionary *storedApp = [[defaults dictionaryForKey:@"config.legacy"] mutableCopy];
    storedApp[@"Fingerprint_Config"] = restored;
    [defaults setObject:storedApp forKey:@"config.legacy"];
    NSDictionary *legacyReadback = [store configurationForApplication:@"config.legacy"];
    assert(!legacyReadback[@"WebKit"]);
    assert([legacyReadback[@"System"] isEqual:restored[@"System"]]);
    assert([legacyReadback[@"Localization"] isEqual:[SHDWFingerprintConfiguration localizationForRegion:@"US"]]);
    assert([legacyReadback[@"Network"] isEqual:restored[@"Network"]]);
    assert([[defaults dictionaryForKey:@"config.legacy"] isEqual:storedApp]);
    assert([store setConfiguration:restored forApplication:@"config.legacy" error:&error]);
    NSDictionary *readback = [store configurationForApplication:@"config.legacy"];
    assert(!readback[@"WebKit"]);
    assert([readback[@"System"] isEqual:restored[@"System"]]);
    assert([readback[@"Localization"] isEqual:[SHDWFingerprintConfiguration localizationForRegion:@"US"]]);
    assert([readback[@"Network"] isEqual:restored[@"Network"]]);
  }
  NSMutableDictionary *transportConfiguration = [chosen mutableCopy];
  for (NSString *transport in @[@"auto", @"native", @"missing"]) {
    NSMutableDictionary *network = [chosen[@"Network"] mutableCopy];
    if ([transport isEqual:@"missing"]) [network removeObjectForKey:@"Transport"];
    else network[@"Transport"] = transport;
    transportConfiguration[@"Network"] = network;
    assert([store setConfiguration:transportConfiguration forApplication:@"config.legacy" error:&error]);
    NSDictionary *readback = [store configurationForApplication:@"config.legacy"];
    NSString *expected = [transport isEqual:@"native"] ? @"native" : @"auto";
    assert([readback[@"Network"][@"Transport"] isEqual:expected]);
    assert([SHDWFingerprintConfiguration usesCurlTransportForConfiguration:readback] == ![transport isEqual:@"native"]);
  }
  assert([store setLocked:YES forApplication:@"config.legacy" error:&error]);
  NSDictionary *lockedConfigApp = [defaults dictionaryForKey:@"config.legacy"];
  assert(![store setConfiguration:configuration forApplication:@"config.legacy" error:&error] && error.code == 6);
  assert([[defaults dictionaryForKey:@"config.legacy"] isEqual:lockedConfigApp]);
  assert(![store setConfiguration:configuration forApplication:@"config.unknown" error:&error] && error.code == 4);
  assert([store setLocked:NO forApplication:@"config.legacy" error:&error]);
  chosen[@"System"] = @{@"Mode":@"profile", @"ProfileID":@"iphone14-5_ios18.7.1_22H31"};
  assert([SHDWFingerprintConfiguration configurationByValidating:chosen error:&error]);
  assert([SHDWFingerprintConfiguration systemProfileForConfiguration:chosen]);
  managerProductType = "iPhone9,2";
  assert(SHDWFingerprintConfiguration.systemProfilesForCurrentDevice.count == 0);
  assert(![SHDWFingerprintConfiguration configurationByValidating:chosen error:&error]);
  assert([SHDWFingerprintConfiguration systemProfileForConfiguration:chosen]);
  assert([SHDWFingerprintConfiguration configurationByValidating:configuration error:&error]);
  managerProductType = "iPhone14,5";
  for (NSDictionary *invalidPart in @[
      @{@"Version":@YES}, @{@"Version":@2}, @{@"UpdatedAt":@YES}, @{@"UpdatedAt":@(-1)},
      @{@"System":@{@"Mode":@"native", @"ProfileID":@"extra"}},
      @{@"System":@{@"Mode":@"profile", @"ProfileID":@"unknown"}},
      @{@"Network":@{@"RadioTechnologies":@[@"5g",@"5g"]}},
      @{@"Network":@{@"RadioTechnologies":@[@"3g"]}},
      @{@"Network":@{@"RadioTechnologies":@"4g"}},
      @{@"Receipts":@{@"InterceptEnabled":@1}},
      @{@"Region":@"FR"}]) {
    NSMutableDictionary *invalid = [configuration mutableCopy]; [invalid addEntriesFromDictionary:invalidPart];
    NSDictionary *beforeInvalid = [defaults dictionaryForKey:@"config.legacy"];
    assert(![store setConfiguration:invalid forApplication:@"config.legacy" error:&error] && error.code == 7);
    assert([[defaults dictionaryForKey:@"config.legacy"] isEqual:beforeInvalid]);
  }
  // Real backup directories protect only the current bundle and identity.
  NSString *backedBundle = @"backed.fixture";
  assert([store registerApplication:backedBundle error:&error]);
  assert([store refreshApplication:backedBundle error:&error]);
  assert([store setLocked:NO forApplication:backedBundle error:&error]);
  NSDictionary *backedApp = [defaults dictionaryForKey:backedBundle];
  NSDictionary *backedData = backedApp[@"Fingerprint_Data"];
  NSString *vendor = [[NSUUID alloc] initWithUUIDString:backedData[@"VendorIdentifier"]].UUIDString;
  NSString *snapshot = [[[backupFixtureRoot stringByAppendingPathComponent:backedBundle] stringByAppendingPathComponent:@"snapshots"] stringByAppendingPathComponent:vendor];
  assert(!SHDWFingerprintDataIsReadOnly(backedBundle, backedData));
  assert([NSFileManager.defaultManager createDirectoryAtPath:snapshot withIntermediateDirectories:YES attributes:nil error:&error]);
  assert(SHDWFingerprintDataIsReadOnly(backedBundle, backedData));
  assert(!SHDWFingerprintDataIsReadOnly(@"other.fixture", backedData));
  assert(!SHDWFingerprintDataIsReadOnly(backedBundle, @{@"VendorIdentifier":NSUUID.UUID.UUIDString}));
  assert(!SHDWFingerprintDataIsReadOnly(backedBundle, @{}));
  assert(!SHDWFingerprintDataIsReadOnly(backedBundle, @{@"VendorIdentifier":@"invalid"}));
  NSString *blocked = [backupFixtureRoot stringByAppendingPathComponent:@"blocked.fixture"];
  assert([[NSData data] writeToFile:blocked atomically:YES]);
  assert(SHDWFingerprintDataIsReadOnly(@"blocked.fixture", backedData));
  assert(SHDWFingerprintDataIsReadOnly(@"../escape", backedData));
  assert([NSFileManager.defaultManager createSymbolicLinkAtPath:[backupFixtureRoot stringByAppendingPathComponent:@"linked.fixture"] withDestinationPath:[backupFixtureRoot stringByAppendingPathComponent:backedBundle] error:&error]);
  assert(SHDWFingerprintDataIsReadOnly(@"linked.fixture", backedData));
  error = nil;
  assert([store refreshApplication:backedBundle error:&error] && !error);
  assert([[defaults dictionaryForKey:backedBundle] isEqual:backedApp]);
  assert([settings refreshFingerprintDataForIdentifier:backedBundle lockOnSuccess:YES]);
  assert([[defaults dictionaryForKey:backedBundle] isEqual:backedApp]);
  assert([store setConfiguration:SHDWFingerprintConfiguration.defaultConfiguration forApplication:backedBundle error:&error]);
  assert([[defaults dictionaryForKey:backedBundle][@"Fingerprint_Data"] isEqual:backedData]);
  assert([store refreshApplication:backedBundle replaceBackedData:YES error:&error]);
  assert(![[defaults dictionaryForKey:backedBundle][@"Fingerprint_Data"] isEqual:backedData]);
  verifyGPS(store, settings);
  verifyBackedGPSFirstEnable(store, settings, NO);
  verifyBackedGPSFirstEnable(store, settings, YES);
  assert([NSFileManager.defaultManager removeItemAtPath:backupFixtureRoot error:&error]);
  puts("fingerprint configuration: validation, hardware catalog, literal radio selections, defaults, read-only legacy, locks, data isolation and rollback passed");
  puts("fingerprint manager: registered default on, registration, persistence, refresh, digest stability, isolation and removal passed");
} }
'''
with tempfile.TemporaryDirectory(prefix="shadow-manager-tests-") as tmp:
    tmp = Path(tmp)
    src, binary = tmp / "test.m", tmp / "test"
    src.write_text(source)
    subprocess.run(["xcrun", "clang", "-fobjc-arc", "-fblocks", "-Wall", "-Wextra", "-Werror",
                    "-Wno-deprecated-declarations", "-Wno-unused-variable", "-fsanitize=address,undefined",
                    "-framework", "Foundation", "-framework", "CoreLocation", "-I", str(framework / "Headers"), "-I", str(framework / "Fingerprint"),
                    str(framework / "Fingerprint/GPSLookup.m"), str(src), "-o", str(binary)], check=True)
    subprocess.run([str(binary), "--migration-write"], check=True)
    subprocess.run([str(binary), "--migration-read"], check=True)
    subprocess.run([str(binary)], check=True)
