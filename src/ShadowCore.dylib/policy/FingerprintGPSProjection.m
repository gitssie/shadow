#import "FingerprintGPSProjection.h"
#import <ImageIO/ImageIO.h>
#include <math.h>

CLLocation *SHDWGPSProjectLocation(CLLocation *location, CLLocationCoordinate2D coordinate, double altitude) {
    if(![location isKindOfClass:CLLocation.class] || !(location.horizontalAccuracy >= 0)) return location;
    CLLocationCoordinate2D original = location.coordinate;
    if(!CLLocationCoordinate2DIsValid(original) ||
       (original.latitude == coordinate.latitude && original.longitude == coordinate.longitude &&
        (!isfinite(altitude) || location.altitude == altitude))) return location;
    if(!isfinite(altitude)) altitude = location.altitude;

    if(@available(iOS 15.0, macOS 12.0, *)) {
        CLLocationSourceInformation *source = location.sourceInformation;
        if(source) {
            return [[CLLocation alloc] initWithCoordinate:coordinate altitude:altitude
                horizontalAccuracy:location.horizontalAccuracy verticalAccuracy:location.verticalAccuracy
                course:location.course courseAccuracy:location.courseAccuracy speed:location.speed
                speedAccuracy:location.speedAccuracy timestamp:location.timestamp sourceInfo:source];
        }
    }
    if(@available(iOS 13.4, macOS 10.15.4, *)) {
        return [[CLLocation alloc] initWithCoordinate:coordinate altitude:altitude
            horizontalAccuracy:location.horizontalAccuracy verticalAccuracy:location.verticalAccuracy
            course:location.course courseAccuracy:location.courseAccuracy speed:location.speed
            speedAccuracy:location.speedAccuracy timestamp:location.timestamp];
    }
    return [[CLLocation alloc] initWithCoordinate:coordinate altitude:altitude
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

static NSDictionary *shdw_photo_time_properties(NSDictionary *properties, NSTimeZone *sourceZone, NSTimeZone *targetZone) {
    if(!sourceZone || !targetZone) return @{};
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.calendar = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    formatter.dateFormat = @"yyyy:MM:dd HH:mm:ss";
    formatter.lenient = NO;
    NSMutableDictionary *updates = [NSMutableDictionary new];
    for(NSArray<NSString *> *field in @[
        @[@"{Exif}", @"DateTimeOriginal", @"OffsetTimeOriginal"],
        @[@"{Exif}", @"DateTimeDigitized", @"OffsetTimeDigitized"],
        @[@"{TIFF}", @"DateTime", @"OffsetTime"],
    ]) {
        id stamp = properties[field[0]][field[1]];
        if(![stamp isKindOfClass:NSString.class] || [stamp length] != 19) continue;
        id offset = properties[@"{Exif}"][field[2]];
        NSTimeZone *zone = sourceZone;
        if([offset isKindOfClass:NSString.class] && [offset length]) {
            if([offset isEqual:@"Z"]) zone = [NSTimeZone timeZoneForSecondsFromGMT:0];
            else {
                const char *bytes = [offset UTF8String];
                if([offset length] != 6 || (bytes[0] != '+' && bytes[0] != '-') || bytes[3] != ':' ||
                   bytes[1] < '0' || bytes[1] > '9' || bytes[2] < '0' || bytes[2] > '9' ||
                   bytes[4] < '0' || bytes[4] > '9' || bytes[5] < '0' || bytes[5] > '9') continue;
                NSInteger hours = (bytes[1] - '0') * 10 + bytes[2] - '0';
                NSInteger minutes = (bytes[4] - '0') * 10 + bytes[5] - '0';
                if(hours > 23 || minutes > 59) continue;
                zone = [NSTimeZone timeZoneForSecondsFromGMT:(bytes[0] == '-' ? -1 : 1) * (hours * 3600 + minutes * 60)];
            }
        }
        formatter.timeZone = zone;
        NSDate *date = [formatter dateFromString:stamp];
        if(!date || ![[formatter stringFromDate:date] isEqual:stamp]) continue;
        formatter.timeZone = targetZone;
        NSString *converted = [formatter stringFromDate:date];
        NSInteger seconds = [targetZone secondsFromGMTForDate:date];
        NSString *convertedOffset = [NSString stringWithFormat:@"%c%02ld:%02ld", seconds < 0 ? '-' : '+',
            (long)labs(seconds) / 3600, (long)(labs(seconds) % 3600) / 60];
        if(!updates[field[0]]) updates[field[0]] = [NSMutableDictionary new];
        updates[field[0]][field[1]] = converted;
        if(!updates[@"{Exif}"]) updates[@"{Exif}"] = [NSMutableDictionary new];
        updates[@"{Exif}"][field[2]] = convertedOffset;
    }
    return updates;
}

static BOOL shdw_photo_write_times(CGMutableImageMetadataRef metadata, NSDictionary *properties, NSDictionary *updates) {
    for(NSString *group in updates) {
        for(NSString *key in updates[group]) {
            NSString *value = updates[group][key];
            if([key hasPrefix:@"DateTime"]) {
                NSMutableString *iso = [value mutableCopy];
                [iso replaceCharactersInRange:NSMakeRange(4, 1) withString:@"-"];
                [iso replaceCharactersInRange:NSMakeRange(7, 1) withString:@"-"];
                [iso replaceCharactersInRange:NSMakeRange(10, 1) withString:@"T"];
                NSString *fractionKey = [key isEqual:@"DateTimeOriginal"] ? @"SubsecTimeOriginal" :
                    ([key isEqual:@"DateTimeDigitized"] ? @"SubsecTimeDigitized" : @"SubsecTime");
                id fraction = properties[@"{Exif}"][fractionKey];
                if([fraction isKindOfClass:NSString.class] && [fraction length] &&
                   [fraction rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location == NSNotFound)
                    [iso appendFormat:@".%@", fraction];
                NSString *offsetKey = [key isEqual:@"DateTimeOriginal"] ? @"OffsetTimeOriginal" :
                    ([key isEqual:@"DateTimeDigitized"] ? @"OffsetTimeDigitized" : @"OffsetTime");
                [iso appendString:updates[@"{Exif}"][offsetKey]];
                value = iso;
            }
            if(!CGImageMetadataSetValueMatchingImageProperty(metadata, (__bridge CFStringRef)group,
                (__bridge CFStringRef)key, (__bridge CFStringRef)value)) return NO;
        }
    }
    return YES;
}

static NSDictionary *shdw_photo_without_time_updates(NSDictionary *properties, NSDictionary *updates) {
    NSMutableDictionary *result = [properties mutableCopy];
    for(NSString *group in updates) {
        NSMutableDictionary *fields = [result[group] mutableCopy];
        [fields removeObjectsForKeys:[updates[group] allKeys]];
        if(fields.count) result[group] = fields;
        else [result removeObjectForKey:group];
    }
    return result;
}

static NSDictionary *shdw_gps_photo_preserved_properties(NSDictionary *properties, BOOL replacesAltitude, BOOL replacesSoftware) {
    NSString *gpsKey = (__bridge NSString *)kCGImagePropertyGPSDictionary;
    NSMutableDictionary *preserved = [properties mutableCopy];
    NSMutableDictionary *gps = [properties[gpsKey] mutableCopy];
    [gps removeObjectsForKeys:@[
        (__bridge NSString *)kCGImagePropertyGPSLatitude, (__bridge NSString *)kCGImagePropertyGPSLatitudeRef,
        (__bridge NSString *)kCGImagePropertyGPSLongitude, (__bridge NSString *)kCGImagePropertyGPSLongitudeRef,
    ]];
    if(replacesAltitude) [gps removeObjectsForKeys:@[
        (__bridge NSString *)kCGImagePropertyGPSAltitude, (__bridge NSString *)kCGImagePropertyGPSAltitudeRef,
    ]];
    [preserved removeObjectForKey:(__bridge NSString *)kCGImagePropertyFileSize];
    if(gps.count) preserved[gpsKey] = gps;
    else [preserved removeObjectForKey:gpsKey];
    if(replacesSoftware) {
        NSString *tiffKey = (__bridge NSString *)kCGImagePropertyTIFFDictionary;
        NSMutableDictionary *tiff = [properties[tiffKey] mutableCopy];
        [tiff removeObjectForKey:(__bridge NSString *)kCGImagePropertyTIFFSoftware];
        if(tiff.count) preserved[tiffKey] = tiff;
        else [preserved removeObjectForKey:tiffKey];
    }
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

static BOOL shdw_gps_photo_verified(CGImageSourceRef source, NSData *output, CLLocationCoordinate2D coordinate, double altitude, NSString *systemVersion, NSDictionary *timeUpdates) {
    CGImageSourceRef written = CGImageSourceCreateWithData((__bridge CFDataRef)output, NULL);
    if(!written) return NO;
    NSDictionary *actual = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(written, 0, NULL));
    CFRelease(written);
    NSDictionary *gps = actual[(__bridge NSString *)kCGImagePropertyGPSDictionary];
    NSNumber *latitude = gps[(__bridge NSString *)kCGImagePropertyGPSLatitude];
    NSNumber *longitude = gps[(__bridge NSString *)kCGImagePropertyGPSLongitude];
    BOOL hasCoordinates = CLLocationCoordinate2DIsValid(coordinate);
    if(hasCoordinates && (!gps || ![latitude isKindOfClass:NSNumber.class] || ![longitude isKindOfClass:NSNumber.class] ||
       !(fabs(latitude.doubleValue - fabs(coordinate.latitude)) < 1e-5) ||
       !(fabs(longitude.doubleValue - fabs(coordinate.longitude)) < 1e-5) ||
       ![gps[(__bridge NSString *)kCGImagePropertyGPSLatitudeRef] isEqual:(coordinate.latitude < 0 ? @"S" : @"N")] ||
       ![gps[(__bridge NSString *)kCGImagePropertyGPSLongitudeRef] isEqual:(coordinate.longitude < 0 ? @"W" : @"E")])) {
        return NO;
    }
    if(hasCoordinates && isfinite(altitude)) {
        id writtenAltitude = gps[(__bridge NSString *)kCGImagePropertyGPSAltitude];
        id reference = gps[(__bridge NSString *)kCGImagePropertyGPSAltitudeRef];
        if(![writtenAltitude isKindOfClass:NSNumber.class] || ![reference isKindOfClass:NSNumber.class] ||
           !(fabs([writtenAltitude doubleValue] - fabs(altitude)) < 0.01) ||
           [reference integerValue] != (altitude < 0 ? 1 : 0)) return NO;
    }
    if(systemVersion.length && ![actual[(__bridge NSString *)kCGImagePropertyTIFFDictionary]
            [(__bridge NSString *)kCGImagePropertyTIFFSoftware] isEqual:systemVersion]) return NO;
    NSDictionary *original = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    for(NSString *group in timeUpdates) {
        for(NSString *key in timeUpdates[group])
            if(![actual[group][key] isEqual:timeUpdates[group][key]]) return NO;
    }
    NSDictionary *before = shdw_gps_photo_preserved_properties(shdw_photo_without_time_updates(original, timeUpdates), hasCoordinates && isfinite(altitude), systemVersion.length > 0);
    NSDictionary *after = shdw_gps_photo_preserved_properties(shdw_photo_without_time_updates(actual, timeUpdates), hasCoordinates && isfinite(altitude), systemVersion.length > 0);
    if(!hasCoordinates) {
        NSString *gpsKey = (__bridge NSString *)kCGImagePropertyGPSDictionary;
        if(![original[gpsKey] isEqual:actual[gpsKey]] && (original[gpsKey] || actual[gpsKey])) return NO;
    }
    return original && shdw_gps_photo_retains_properties(before, after);
}

NSData *SHDWFingerprintProjectPhotoWithTimeZone(NSData *data, CLLocationCoordinate2D coordinate, double altitude, NSString *systemVersion, NSTimeZone *sourceZone, NSTimeZone *targetZone) {
    BOOL hasCoordinates = CLLocationCoordinate2DIsValid(coordinate);
    if(![systemVersion isKindOfClass:NSString.class]) systemVersion = nil;
    if(![data isKindOfClass:NSData.class] || !data.length || (!hasCoordinates && !systemVersion.length && !targetZone)) return data;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if(!source) return data;

    NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    NSDictionary *timeUpdates = shdw_photo_time_properties(properties, sourceZone, targetZone);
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
        BOOL altitudeWritten = !hasCoordinates || !isfinite(altitude) || (metadata &&
            CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyGPSDictionary,
                kCGImagePropertyGPSAltitude, (__bridge CFStringRef)[NSString stringWithFormat:@"%.0f/1000000", round(fabs(altitude) * 1000000)]) &&
            CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyGPSDictionary,
                kCGImagePropertyGPSAltitudeRef, (__bridge CFNumberRef)@(altitude < 0 ? 1 : 0)));
        BOOL coordinatesWritten = !hasCoordinates || (metadata &&
           CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyGPSDictionary,
               kCGImagePropertyGPSLatitude, (__bridge CFStringRef)latitude) &&
           CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyGPSDictionary,
               kCGImagePropertyGPSLatitudeRef, coordinate.latitude < 0 ? CFSTR("S") : CFSTR("N")) &&
           CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyGPSDictionary,
               kCGImagePropertyGPSLongitude, (__bridge CFStringRef)longitude) &&
           CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyGPSDictionary,
               kCGImagePropertyGPSLongitudeRef, coordinate.longitude < 0 ? CFSTR("W") : CFSTR("E")));
        BOOL softwareWritten = !systemVersion.length || (metadata &&
            CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyTIFFDictionary,
                kCGImagePropertyTIFFSoftware, (__bridge CFStringRef)systemVersion));
        if(metadata && altitudeWritten && coordinatesWritten && softwareWritten &&
           shdw_photo_write_times(metadata, properties, timeUpdates)) {
            NSDictionary *options = @{
                (__bridge NSString *)kCGImageDestinationMetadata: (__bridge id)metadata,
                (__bridge NSString *)kCGImageDestinationMergeMetadata: @(!heic),
            };
            NSMutableData *output = [NSMutableData data];
            CGImageDestinationRef destination = CGImageDestinationCreateWithData(
                (__bridge CFMutableDataRef)output, type, 1, NULL);
            if(destination) {
                if(CGImageDestinationCopyImageSource(destination, source, (__bridge CFDictionaryRef)options, NULL) &&
                   shdw_gps_photo_verified(source, output, coordinate, altitude, systemVersion, timeUpdates)) result = [output copy];
                CFRelease(destination);
            }
        }
        if(metadata) CFRelease(metadata);
    }
    CFRelease(source);
    return result;
}

NSData *SHDWFingerprintProjectPhoto(NSData *data, CLLocationCoordinate2D coordinate, double altitude, NSString *systemVersion) {
    return SHDWFingerprintProjectPhotoWithTimeZone(data, coordinate, altitude, systemVersion, nil, nil);
}

NSData *SHDWGPSProjectPhoto(NSData *data, CLLocationCoordinate2D coordinate, double altitude) {
    return SHDWFingerprintProjectPhoto(data, coordinate, altitude, nil);
}
