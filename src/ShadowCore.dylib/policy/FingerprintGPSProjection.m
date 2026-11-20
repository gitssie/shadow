#import "FingerprintGPSProjection.h"
#import <ImageIO/ImageIO.h>
#include <math.h>

CLLocation *SHDWGPSProjectLocation(CLLocation *location, CLLocationCoordinate2D coordinate) {
    if(![location isKindOfClass:CLLocation.class] || !(location.horizontalAccuracy >= 0)) return location;
    CLLocationCoordinate2D original = location.coordinate;
    if(!CLLocationCoordinate2DIsValid(original) ||
       (original.latitude == coordinate.latitude && original.longitude == coordinate.longitude)) return location;

    if(@available(iOS 15.0, macOS 12.0, *)) {
        CLLocationSourceInformation *source = location.sourceInformation;
        if(source) {
            return [[CLLocation alloc] initWithCoordinate:coordinate altitude:location.altitude
                horizontalAccuracy:location.horizontalAccuracy verticalAccuracy:location.verticalAccuracy
                course:location.course courseAccuracy:location.courseAccuracy speed:location.speed
                speedAccuracy:location.speedAccuracy timestamp:location.timestamp sourceInfo:source];
        }
    }
    if(@available(iOS 13.4, macOS 10.15.4, *)) {
        return [[CLLocation alloc] initWithCoordinate:coordinate altitude:location.altitude
            horizontalAccuracy:location.horizontalAccuracy verticalAccuracy:location.verticalAccuracy
            course:location.course courseAccuracy:location.courseAccuracy speed:location.speed
            speedAccuracy:location.speedAccuracy timestamp:location.timestamp];
    }
    return [[CLLocation alloc] initWithCoordinate:coordinate altitude:location.altitude
        horizontalAccuracy:location.horizontalAccuracy verticalAccuracy:location.verticalAccuracy
        course:location.course speed:location.speed timestamp:location.timestamp];
}

// ImageIO maps these properties through the XMP GPSCoordinate text type.
static NSString *shdw_gps_metadata_coordinate(double coordinate, char direction) {
    double degrees = floor(fabs(coordinate));
    double minutes = round((fabs(coordinate) - degrees) * 60.0 * 1000000000.0) / 1000000000.0;
    if(minutes >= 60.0) {
        degrees += 1.0;
        minutes = 0.0;
    }
    return [NSString stringWithFormat:@"%.0f,%.9f%c", degrees, minutes, direction];
}

static NSDictionary *shdw_gps_photo_preserved_properties(NSDictionary *properties) {
    NSString *gpsKey = (__bridge NSString *)kCGImagePropertyGPSDictionary;
    NSMutableDictionary *preserved = [properties mutableCopy];
    NSMutableDictionary *gps = [properties[gpsKey] mutableCopy];
    [gps removeObjectsForKeys:@[
        (__bridge NSString *)kCGImagePropertyGPSLatitude, (__bridge NSString *)kCGImagePropertyGPSLatitudeRef,
        (__bridge NSString *)kCGImagePropertyGPSLongitude, (__bridge NSString *)kCGImagePropertyGPSLongitudeRef,
    ]];
    [preserved removeObjectForKey:(__bridge NSString *)kCGImagePropertyFileSize];
    if(gps.count) preserved[gpsKey] = gps;
    else [preserved removeObjectForKey:gpsKey];
    return preserved;
}

static BOOL shdw_gps_photo_retains_properties(NSDictionary *original, NSDictionary *written) {
    for(NSString *key in original) {
        id expected = original[key];
        id actual = written[key];
        if([expected isKindOfClass:NSDictionary.class] && [actual isKindOfClass:NSDictionary.class]) {
            if(!shdw_gps_photo_retains_properties(expected, actual)) return NO;
        } else if(![expected isEqual:actual]) {
            return NO;
        }
    }
    return YES;
}

static BOOL shdw_gps_photo_verified(CGImageSourceRef source, NSData *output, CLLocationCoordinate2D coordinate) {
    CGImageSourceRef written = CGImageSourceCreateWithData((__bridge CFDataRef)output, NULL);
    if(!written) return NO;
    NSDictionary *actual = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(written, 0, NULL));
    CFRelease(written);
    NSDictionary *gps = actual[(__bridge NSString *)kCGImagePropertyGPSDictionary];
    NSNumber *latitude = gps[(__bridge NSString *)kCGImagePropertyGPSLatitude];
    NSNumber *longitude = gps[(__bridge NSString *)kCGImagePropertyGPSLongitude];
    if(!gps || ![latitude isKindOfClass:NSNumber.class] || ![longitude isKindOfClass:NSNumber.class] ||
       !(fabs(latitude.doubleValue - fabs(coordinate.latitude)) < 1e-5) ||
       !(fabs(longitude.doubleValue - fabs(coordinate.longitude)) < 1e-5) ||
       ![gps[(__bridge NSString *)kCGImagePropertyGPSLatitudeRef] isEqual:(coordinate.latitude < 0 ? @"S" : @"N")] ||
       ![gps[(__bridge NSString *)kCGImagePropertyGPSLongitudeRef] isEqual:(coordinate.longitude < 0 ? @"W" : @"E")]) {
        return NO;
    }
    NSDictionary *original = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    return original && shdw_gps_photo_retains_properties(shdw_gps_photo_preserved_properties(original),
                                                        shdw_gps_photo_preserved_properties(actual));
}

NSData *SHDWGPSProjectPhoto(NSData *data, CLLocationCoordinate2D coordinate) {
    if(![data isKindOfClass:NSData.class] || !data.length || !CLLocationCoordinate2DIsValid(coordinate)) return data;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if(!source) return data;

    CFStringRef type = CGImageSourceGetType(source);
    NSData *result = data;
    if(type && (CFEqual(type, CFSTR("public.jpeg")) || CFEqual(type, CFSTR("public.heic"))) &&
       CGImageSourceGetCount(source) == 1) {
        NSString *latitude = shdw_gps_metadata_coordinate(coordinate.latitude, coordinate.latitude < 0 ? 'S' : 'N');
        NSString *longitude = shdw_gps_metadata_coordinate(coordinate.longitude, coordinate.longitude < 0 ? 'W' : 'E');
        // HEIC only updates EXIF with a replacement metadata set.
        BOOL heic = CFEqual(type, CFSTR("public.heic"));
        CGImageMetadataRef original = heic ? CGImageSourceCopyMetadataAtIndex(source, 0, NULL) : NULL;
        CGMutableImageMetadataRef metadata = original ? CGImageMetadataCreateMutableCopy(original) :
            CGImageMetadataCreateMutable();
        if(original) CFRelease(original);
        if(metadata &&
           CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyGPSDictionary,
               kCGImagePropertyGPSLatitude, (__bridge CFStringRef)latitude) &&
           CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyGPSDictionary,
               kCGImagePropertyGPSLatitudeRef, coordinate.latitude < 0 ? CFSTR("S") : CFSTR("N")) &&
           CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyGPSDictionary,
               kCGImagePropertyGPSLongitude, (__bridge CFStringRef)longitude) &&
           CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyGPSDictionary,
               kCGImagePropertyGPSLongitudeRef, coordinate.longitude < 0 ? CFSTR("W") : CFSTR("E"))) {
            NSDictionary *options = @{
                (__bridge NSString *)kCGImageDestinationMetadata: (__bridge id)metadata,
                (__bridge NSString *)kCGImageDestinationMergeMetadata: @(!heic),
            };
            NSMutableData *output = [NSMutableData data];
            CGImageDestinationRef destination = CGImageDestinationCreateWithData(
                (__bridge CFMutableDataRef)output, type, 1, NULL);
            if(destination) {
                if(CGImageDestinationCopyImageSource(destination, source, (__bridge CFDictionaryRef)options, NULL) &&
                   shdw_gps_photo_verified(source, output, coordinate)) result = [output copy];
                CFRelease(destination);
            }
        }
        if(metadata) CFRelease(metadata);
    }
    CFRelease(source);
    return result;
}
