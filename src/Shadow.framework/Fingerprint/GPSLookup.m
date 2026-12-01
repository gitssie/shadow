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

static NSData *SHDWGPSFetchResponse(NSURL *url) {
  NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
  configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
  configuration.URLCache = nil;
  configuration.timeoutIntervalForRequest = kSHDWGPSLookupTimeout;
  configuration.timeoutIntervalForResource = kSHDWGPSLookupTimeout;
  NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration];
  dispatch_semaphore_t finished = dispatch_semaphore_create(0);
  __block NSData *result;
  NSURLSessionDataTask *task = [session dataTaskWithURL:url
      completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
    if (!error && [response isKindOfClass:NSHTTPURLResponse.class] &&
        [response.URL.scheme isEqualToString:@"https"] &&
        [response.URL.host isEqualToString:url.host]) {
      NSInteger status = [(NSHTTPURLResponse *)response statusCode];
      if (status >= 200 && status < 300 && data.length <= kSHDWGPSResponseLimit) result = data;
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
  return result;
}

NSNumber *SHDWFingerprintAltitudeFromResponse(NSData *data) {
  if (!data.length || data.length > kSHDWGPSResponseLimit) return nil;
  id result = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  id values = [result isKindOfClass:NSDictionary.class] ? result[@"elevation"] : nil;
  if (![values isKindOfClass:NSArray.class] || [values count] != 1) return nil;
  return SHDWGPSAltitudeValid(values[0]) ? values[0] : nil;
}

NSDictionary *SHDWFingerprintGPSWithAltitude(NSDictionary *gps) {
  if (!SHDWGPSDataValid(gps)) return nil;
  if (SHDWGPSAltitudeValid(gps[@"Altitude"])) return gps;
  NSURLComponents *url = [NSURLComponents componentsWithString:@"https://api.open-meteo.com/v1/elevation"];
  url.queryItems = @[
    [NSURLQueryItem queryItemWithName:@"latitude" value:[gps[@"Latitude"] stringValue]],
    [NSURLQueryItem queryItemWithName:@"longitude" value:[gps[@"Longitude"] stringValue]],
  ];
  // Open-Meteo returns terrain elevation in metres from Copernicus GLO-90.
  NSNumber *altitude = SHDWFingerprintAltitudeFromResponse(SHDWGPSFetchResponse(url.URL));
  if (!altitude) return nil;
  NSMutableDictionary *updated = [gps mutableCopy];
  updated[@"Altitude"] = altitude;
  return [updated copy];
}

NSDictionary *SHDWFetchFingerprintGPS(void) {
  NSURL *url = [NSURL URLWithString:@"https://ipwho.is/?fields=ip,success,latitude,longitude"];
  NSDictionary *gps = SHDWFingerprintGPSFromResponse(SHDWGPSFetchResponse(url), NSDate.date);
  return SHDWFingerprintGPSWithAltitude(gps);
}

static double SHDWGPSRandomUnit(void) {
  return ((double)arc4random() + 0.5) / 4294967296.0;
}

NSDictionary *SHDWPrepareFingerprintGPS(NSDictionary *app) {
  if (!SHDWGPSConfigEnabled(app[@"Fingerprint_Config"])) return @{};
  id data = app[@"Fingerprint_Data"];
  id anchor = [data isKindOfClass:NSDictionary.class] ? data[@"GPSAnchor"] : nil;
  if (!SHDWGPSDataValid(anchor)) return nil;
  id sample = data[@"GPS"];
  id altitude = [sample isKindOfClass:NSDictionary.class] ? sample[@"Altitude"] : nil;
  if (!altitude) altitude = anchor[@"Altitude"];
  if (!SHDWGPSAltitudeValid(altitude)) return nil;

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
    @"Altitude": altitude,
  };
  return @{@"Anchor":anchor, @"GPS":gps};
}

BOOL SHDWPreparedFingerprintGPSValid(NSDictionary *app, NSDictionary *prepared) {
  if (![prepared isKindOfClass:NSDictionary.class]) return NO;
  if (!SHDWGPSConfigEnabled(app[@"Fingerprint_Config"])) return prepared.count == 0;
  id data = app[@"Fingerprint_Data"];
  id anchor = [data isKindOfClass:NSDictionary.class] ? data[@"GPSAnchor"] : nil;
  return prepared.count == 2 && [anchor isEqual:prepared[@"Anchor"]] &&
      SHDWGPSAltitudeValid(prepared[@"GPS"][@"Altitude"]) &&
      SHDWGPSSampleMatchesAnchor(prepared[@"GPS"], anchor);
}
