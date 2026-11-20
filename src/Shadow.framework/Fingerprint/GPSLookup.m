#import "GPSLookup.h"

static const NSTimeInterval kSHDWGPSLookupTimeout = 8;
static const NSUInteger kSHDWGPSResponseLimit = 4096;

NSDictionary *SHDWFingerprintGPSFromResponse(NSData *data, NSDate *checkedAt) {
  if (!data.length || data.length > kSHDWGPSResponseLimit || !checkedAt) return nil;
  id result = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  if (![result isKindOfClass:NSDictionary.class] ||
      ![result[@"success"] isKindOfClass:NSNumber.class] ||
      CFGetTypeID((__bridge CFTypeRef)result[@"success"]) != CFBooleanGetTypeID() ||
      ![result[@"success"] boolValue]) return nil;
  NSDictionary *gps = @{
    @"Latitude": result[@"latitude"] ?: NSNull.null,
    @"Longitude": result[@"longitude"] ?: NSNull.null,
    @"SourceIP": result[@"ip"] ?: NSNull.null,
    @"CheckedAt": checkedAt,
  };
  return SHDWGPSDataValid(gps) ? gps : nil;
}

NSDictionary *SHDWFetchFingerprintGPS(void) {
  NSURL *url = [NSURL URLWithString:@"https://ipwho.is/?fields=ip,success,latitude,longitude"];
  NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
  configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
  configuration.URLCache = nil;
  configuration.timeoutIntervalForRequest = kSHDWGPSLookupTimeout;
  configuration.timeoutIntervalForResource = kSHDWGPSLookupTimeout;
  NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration];
  dispatch_semaphore_t finished = dispatch_semaphore_create(0);
  __block NSDictionary *gps;
  NSURLSessionDataTask *task = [session dataTaskWithURL:url
      completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
    if (!error && [response isKindOfClass:NSHTTPURLResponse.class] &&
        [response.URL.scheme isEqualToString:@"https"] &&
        [response.URL.host isEqualToString:url.host]) {
      NSInteger status = [(NSHTTPURLResponse *)response statusCode];
      if (status >= 200 && status < 300) gps = SHDWFingerprintGPSFromResponse(data, NSDate.date);
    }
    dispatch_semaphore_signal(finished);
  }];
  [task resume];
  if (dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(kSHDWGPSLookupTimeout * NSEC_PER_SEC))) != 0) {
    [session invalidateAndCancel];
    return nil;
  }
  [session finishTasksAndInvalidate];
  return gps;
}

static double SHDWGPSRandomUnit(void) {
  return ((double)arc4random() + 0.5) / 4294967296.0;
}

NSDictionary *SHDWPrepareFingerprintGPS(NSDictionary *app) {
  if (!SHDWGPSConfigEnabled(app[@"Fingerprint_Config"])) return @{};
  id data = app[@"Fingerprint_Data"];
  id anchor = [data isKindOfClass:NSDictionary.class] ? data[@"GPSAnchor"] : nil;
  if (!SHDWGPSDataValid(anchor)) return nil;

  double latitude = [anchor[@"Latitude"] doubleValue] * M_PI / 180;
  double longitude = [anchor[@"Longitude"] doubleValue] * M_PI / 180;
  double distance = sqrt(SHDWGPSRandomUnit()) * kSHDWGPSMaximumDistance / kSHDWGPSEarthRadius;
  double bearing = 2 * M_PI * SHDWGPSRandomUnit();
  double radial = cos(latitude) * cos(distance) -
      sin(latitude) * sin(distance) * cos(bearing);
  double east = sin(distance) * sin(bearing);
  double z = sin(latitude) * cos(distance) + cos(latitude) * sin(distance) * cos(bearing);
  double x = radial * cos(longitude) - east * sin(longitude);
  double y = radial * sin(longitude) + east * cos(longitude);
  double newLatitude = atan2(z, hypot(x, y));
  double newLongitude = atan2(y, x);
  NSDictionary *gps = @{
    @"Latitude": @(newLatitude * 180 / M_PI), @"Longitude": @(newLongitude * 180 / M_PI),
    @"SourceIP": anchor[@"SourceIP"], @"CheckedAt": anchor[@"CheckedAt"],
  };
  return @{@"Anchor":anchor, @"GPS":gps};
}

BOOL SHDWPreparedFingerprintGPSValid(NSDictionary *app, NSDictionary *prepared) {
  if (![prepared isKindOfClass:NSDictionary.class]) return NO;
  if (!SHDWGPSConfigEnabled(app[@"Fingerprint_Config"])) return prepared.count == 0;
  id data = app[@"Fingerprint_Data"];
  id anchor = [data isKindOfClass:NSDictionary.class] ? data[@"GPSAnchor"] : nil;
  return prepared.count == 2 && [anchor isEqual:prepared[@"Anchor"]] &&
      SHDWGPSSampleMatchesAnchor(prepared[@"GPS"], anchor);
}
