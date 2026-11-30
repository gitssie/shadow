#import <CoreLocation/CoreLocation.h>
#import <Foundation/Foundation.h>

CLLocation *SHDWGPSProjectLocation(CLLocation *location, CLLocationCoordinate2D coordinate, double altitude);
NSData *SHDWGPSProjectPhoto(NSData *data, CLLocationCoordinate2D coordinate, double altitude);
NSData *SHDWFingerprintProjectPhoto(NSData *data, CLLocationCoordinate2D coordinate, double altitude, NSString *systemVersion);
NSData *SHDWFingerprintProjectPhotoWithTimeZone(NSData *data, CLLocationCoordinate2D coordinate, double altitude, NSString *systemVersion, NSTimeZone *sourceZone, NSTimeZone *targetZone);
