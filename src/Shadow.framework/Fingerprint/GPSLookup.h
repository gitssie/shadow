#ifndef shadow_fingerprint_gps_lookup_h
#define shadow_fingerprint_gps_lookup_h

#import <Shadow/FingerprintGPS.h>

static inline BOOL SHDWFingerprintGPSFieldsValid(id data) {
  return [data isKindOfClass:NSDictionary.class] &&
      SHDWGPSSampleMatchesAnchor(data[@"GPS"], data[@"GPSAnchor"]);
}

static inline BOOL SHDWFingerprintGPSOnlyData(id data) {
  return [data isKindOfClass:NSDictionary.class] && [data count] == 2 &&
         data[@"GPSAnchor"] && data[@"GPS"];
}

NSDictionary *SHDWFingerprintGPSFromResponse(NSData *data, NSDate *checkedAt);
NSDictionary *SHDWFetchFingerprintGPS(void);
NSDictionary *SHDWFingerprintGPSWithAltitude(NSDictionary *gps);
NSNumber *SHDWFingerprintAltitudeFromResponse(NSData *data);
NSDictionary *SHDWPrepareFingerprintGPS(NSDictionary *app);
BOOL SHDWPreparedFingerprintGPSValid(NSDictionary *app, NSDictionary *prepared);

#endif
