#ifndef shadow_fingerprint_gps_h
#define shadow_fingerprint_gps_h

#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#include <arpa/inet.h>
#include <math.h>
#include <string.h>

static inline BOOL SHDWGPSCoordinatesValid(id latitude, id longitude) {
    if (![latitude isKindOfClass:NSNumber.class] || ![longitude isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)latitude) == CFBooleanGetTypeID() ||
        CFGetTypeID((__bridge CFTypeRef)longitude) == CFBooleanGetTypeID()) return NO;
    double lat = [latitude doubleValue];
    double lon = [longitude doubleValue];
    return isfinite(lat) && isfinite(lon) && fabs(lat) <= 90.0 && fabs(lon) <= 180.0;
}

static inline BOOL SHDWGPSAddressValid(id address) {
  if (![address isKindOfClass:NSString.class]) return NO;
  const char *bytes = [address UTF8String];
  if (!bytes || strlen(bytes) != [address lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) return NO;
  struct in_addr ipv4;
  struct in6_addr ipv6;
  return inet_pton(AF_INET, bytes, &ipv4) == 1 || inet_pton(AF_INET6, bytes, &ipv6) == 1;
}

static inline BOOL SHDWGPSAltitudeValid(id value) {
  return [value isKindOfClass:NSNumber.class] &&
      CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID() &&
      isfinite([value doubleValue]) && [value doubleValue] >= -12000 && [value doubleValue] <= 10000;
}

static inline BOOL SHDWGPSDataValid(id value) {
  if (![value isKindOfClass:NSDictionary.class] ||
      [value count] != (value[@"Altitude"] ? 5 : 4) ||
      (value[@"Altitude"] && !SHDWGPSAltitudeValid(value[@"Altitude"]))) return NO;
  id date = value[@"CheckedAt"];
  return SHDWGPSCoordinatesValid(value[@"Latitude"], value[@"Longitude"]) &&
      SHDWGPSAddressValid(value[@"SourceIP"]) && [date isKindOfClass:NSDate.class] &&
      isfinite([date timeIntervalSince1970]) && [date timeIntervalSince1970] > 0;
}

static inline BOOL SHDWGPSConfigEnabled(id configuration) {
  id gps = [configuration isKindOfClass:NSDictionary.class] ? configuration[@"GPS"] : nil;
  id enabled = [gps isKindOfClass:NSDictionary.class] ? gps[@"Enabled"] : nil;
  return [enabled isKindOfClass:NSNumber.class] &&
      CFGetTypeID((__bridge CFTypeRef)enabled) == CFBooleanGetTypeID() && [enabled boolValue];
}

// The maximum WGS84 curvature radius bounds distance at all latitudes.
static const double kSHDWGPSEarthRadius = 6399594;
static const double kSHDWGPSMaximumDistance = 6000;

static inline BOOL SHDWGPSSampleMatchesAnchor(id sample, id anchor) {
  if (!SHDWGPSDataValid(sample) || !SHDWGPSDataValid(anchor) ||
      ![sample[@"SourceIP"] isEqual:anchor[@"SourceIP"]] ||
      ![sample[@"CheckedAt"] isEqual:anchor[@"CheckedAt"]]) return NO;

  double latitude = [anchor[@"Latitude"] doubleValue] * M_PI / 180;
  double longitude = [anchor[@"Longitude"] doubleValue] * M_PI / 180;
  double newLatitude = [sample[@"Latitude"] doubleValue] * M_PI / 180;
  double newLongitude = [sample[@"Longitude"] doubleValue] * M_PI / 180;
  double latitudeTerm = sin((newLatitude - latitude) / 2);
  double longitudeTerm = sin((newLongitude - longitude) / 2);
  double haversine = latitudeTerm * latitudeTerm +
      cos(latitude) * cos(newLatitude) * longitudeTerm * longitudeTerm;
  double limitTerm = sin(kSHDWGPSMaximumDistance / (2 * kSHDWGPSEarthRadius));
  return haversine <= limitTerm * limitTerm;
}

#endif
