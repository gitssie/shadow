"""Exercise GPS projection with real Core Location objects and ImageIO bytes."""
from pathlib import Path
import subprocess
import sys
import tempfile

if sys.platform != "darwin":
    raise SystemExit("This optional check requires Core Location and ImageIO")

root = Path(__file__).resolve().parents[1]
core = root / "src/ShadowCore.dylib"
policy = core / "policy"
headers = root / "src/Shadow.framework/Headers"
fixture = r'''
#import "FingerprintGPSProjection.h"
#import "SHDWHookSession.h"
#import <Shadow/Core.h>
#import <Shadow/FingerprintConfiguration.h>
#import <ImageIO/ImageIO.h>
#include <errno.h>
#include <assert.h>
#include <math.h>

void shdw_universal_fingerprint_gps(SHDWHookSession *hooks, NSString *bundleID);

static _Thread_local NSUInteger internalDepth;
static NSDictionary *configuration;
static NSDictionary *fingerprintData;
static NSData *photoData;
static NSTimeZone *nativeZone;
static NSTimeZone *readNativeZone(id receiver, SEL selector) {
    (void)receiver; (void)selector;
    assert(internalDepth);
    return nativeZone;
}
static CLLocation *managerLocation;
static id __weak nativeDelegate;
static NSUInteger installs;
static NSMutableArray<BOOL (^)(SHDWHookSession *)> *pending;

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wincomplete-implementation"
@implementation Shadow
+ (void)shdwEnterInternalRead { internalDepth++; }
+ (void)shdwExitInternalRead { assert(internalDepth); internalDepth--; }
+ (BOOL)shdwIsInternalRead { return internalDepth > 0; }
@end

static void setNativeDelegate(id receiver, SEL selector, id delegate) {
    (void)receiver;
    (void)selector;
    nativeDelegate = delegate;
    errno = EDOM;
}

static CLLocation *readNativeLocation(id receiver, SEL selector) {
    (void)receiver;
    (void)selector;
    errno = EDOM;
    return managerLocation;
}

static NSData *readNativePhoto(id receiver, SEL selector) {
    (void)receiver;
    (void)selector;
    errno = EDOM;
    return photoData;
}

@implementation SHDWHookSession
- (BOOL)performWhenTargetAvailable:(BOOL (^)(SHDWHookSession *session))attempt {
    if(attempt(self)) return YES;
    [pending addObject:[attempt copy]];
    return NO;
}
- (BOOL)hookMessageInClass:(Class)cls withSelector:(SEL)selector
           withReplacement:(void *)replacement outOldPtr:(void **)oldPtr {
    Method method = class_getInstanceMethod(cls, selector);
    assert(method);
    if(cls == CLLocationManager.class && selector == @selector(setDelegate:)) {
        *oldPtr = (void *)setNativeDelegate;
    } else if(cls == CLLocationManager.class && selector == @selector(location)) {
        *oldPtr = (void *)readNativeLocation;
    } else {
        *oldPtr = (void *)method_getImplementation(method);
    }
    method_setImplementation(method, (IMP)replacement);
    installs++;
    return YES;
}
@end
#pragma clang diagnostic pop

NSDictionary *SHDWFingerprintConfig(NSString *bundle) {
    assert([bundle isEqual:@"app.fixture"] && internalDepth);
    return configuration;
}
NSDictionary *SHDWFingerprintData(NSString *bundle) {
    assert([bundle isEqual:@"app.fixture"] && internalDepth);
    return fingerprintData;
}
NSDictionary *SHDWFingerprintSystem(NSString *bundle) {
    assert([bundle isEqual:@"app.fixture"] && internalDepth);
    return @{@"Version":@"18.7.8"};
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wincomplete-implementation"
@implementation SHDWFingerprintConfiguration
+ (NSDictionary *)resolvedLocalizationForConfiguration:(NSDictionary *)value {
    assert(internalDepth);
    return value[@"Localization"];
}
@end
#pragma clang diagnostic pop

@interface GPSFixtureDelegate : NSObject<CLLocationManagerDelegate>
@property(nonatomic, copy) NSArray<CLLocation *> *latest;
@property(nonatomic, strong) CLLocation *legacyLocation;
@property(nonatomic, strong) CLLocation *oldLocation;
@end
@implementation GPSFixtureDelegate
- (void)locationManager:(CLLocationManager *)manager didUpdateLocations:(NSArray<CLLocation *> *)locations {
    assert(manager && errno == EDOM);
    self.latest = locations;
}
- (void)locationManager:(CLLocationManager *)manager didUpdateToLocation:(CLLocation *)location
           fromLocation:(CLLocation *)oldLocation {
    assert(manager && errno == EDOM);
    self.legacyLocation = location;
    self.oldLocation = oldLocation;
}
@end

static NSData *nativePhotoDetails(CFStringRef type, BOOL hasGPS, NSString *stamp, NSString *offset) {
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(NULL, 16, 16, 8, 0, colorSpace,
                                                  (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGColorSpaceRelease(colorSpace);
    assert(context);
    CGContextSetRGBFillColor(context, 0.2, 0.3, 0.4, 1);
    CGContextFillRect(context, CGRectMake(0, 0, 16, 16));
    CGImageRef image = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    assert(image);

    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData(
        (__bridge CFMutableDataRef)data, type, 1, NULL);
    BOOL encoded = NO;
    if(destination) {
        NSMutableDictionary *properties = [@{
            (__bridge NSString *)kCGImagePropertyTIFFDictionary: @{
                (__bridge NSString *)kCGImagePropertyTIFFSoftware: @"16.3",
                @"DateTime": stamp,
                (__bridge NSString *)kCGImagePropertyTIFFMake: @"Apple",
                (__bridge NSString *)kCGImagePropertyTIFFModel: @"iPhone 13",
                (__bridge NSString *)kCGImagePropertyTIFFHostComputer: @"iPhone 13",
            },
            (__bridge NSString *)kCGImagePropertyOrientation: @6,
            (__bridge NSString *)kCGImagePropertyExifDictionary: @{
                (__bridge NSString *)kCGImagePropertyExifDateTimeOriginal: stamp,
                @"DateTimeDigitized": stamp,
                @"SubsecTimeOriginal": @"281",
                @"SubsecTimeDigitized": @"281",
                (__bridge NSString *)kCGImagePropertyExifUserComment: @"retain this",
            },
        } mutableCopy];
        if(offset) {
            NSMutableDictionary *exif = [properties[@"{Exif}"] mutableCopy];
            for(NSString *key in @[@"OffsetTime", @"OffsetTimeOriginal", @"OffsetTimeDigitized"]) exif[key] = offset;
            properties[@"{Exif}"] = exif;
        }
        if(hasGPS) properties[(__bridge NSString *)kCGImagePropertyGPSDictionary] = @{
                (__bridge NSString *)kCGImagePropertyGPSLatitude: @10,
                (__bridge NSString *)kCGImagePropertyGPSLatitudeRef: @"S",
                (__bridge NSString *)kCGImagePropertyGPSLongitude: @20,
                (__bridge NSString *)kCGImagePropertyGPSLongitudeRef: @"E",
                (__bridge NSString *)kCGImagePropertyGPSAltitude: @30,
                (__bridge NSString *)kCGImagePropertyGPSAltitudeRef: @0,
        };
        CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)properties);
        encoded = CGImageDestinationFinalize(destination);
        CFRelease(destination);
    }
    CGImageRelease(image);
    return encoded ? data : nil;
}

static NSData *nativePhoto(CFStringRef type, BOOL hasGPS) {
    return nativePhotoDetails(type, hasGPS, @"2020:01:02 03:04:05", nil);
}

static NSDictionary *properties(NSData *data, CFStringRef type) {
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    assert(source && CFEqual(CGImageSourceGetType(source), type));
    NSDictionary *result = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    CFRelease(source);
    return result;
}

static NSData *jpegCodingData(NSData *data) {
    const uint8_t *bytes = data.bytes;
    NSMutableData *coding = [NSMutableData data];
    assert(data.length > 4 && bytes[0] == 0xff && bytes[1] == 0xd8);
    for(NSUInteger offset = 2; offset + 4 <= data.length;) {
        assert(bytes[offset] == 0xff);
        uint8_t marker = bytes[offset + 1];
        if(marker == 0xda) {
            [coding appendBytes:bytes + offset length:data.length - offset];
            return coding;
        }
        NSUInteger length = ((NSUInteger)bytes[offset + 2] << 8) | bytes[offset + 3];
        assert(length >= 2 && length + 2 <= data.length - offset);
        if(marker < 0xe0 || marker > 0xef) [coding appendBytes:bytes + offset length:length + 2];
        offset += length + 2;
    }
    abort();
}

static void assertPhotoAltitude(NSData *native, CFStringRef type, CLLocationCoordinate2D coordinate, double altitude) {
    NSData *data = SHDWFingerprintProjectPhotoWithTimeZone(native, coordinate, altitude, nil, nil, nil);
    assert(data && data != native);
    NSDictionary *before = properties(native, type);
    NSDictionary *after = properties(data, type);
    NSString *gpsKey = (__bridge NSString *)kCGImagePropertyGPSDictionary;
    NSDictionary *gps = after[gpsKey];
    assert(gps);
    assert(fabs([gps[(__bridge NSString *)kCGImagePropertyGPSLatitude] doubleValue] -
                fabs(coordinate.latitude)) < 1e-5);
    assert(fabs([gps[(__bridge NSString *)kCGImagePropertyGPSLongitude] doubleValue] -
                fabs(coordinate.longitude)) < 1e-5);
    assert([gps[(__bridge NSString *)kCGImagePropertyGPSLatitudeRef]
            isEqual:(coordinate.latitude < 0 ? @"S" : @"N")]);
    assert([gps[(__bridge NSString *)kCGImagePropertyGPSLongitudeRef]
            isEqual:(coordinate.longitude < 0 ? @"W" : @"E")]);
    NSMutableDictionary *preservedGPS = [gps mutableCopy];
    [preservedGPS removeObjectsForKeys:@[
        (__bridge NSString *)kCGImagePropertyGPSLatitude,
        (__bridge NSString *)kCGImagePropertyGPSLatitudeRef,
        (__bridge NSString *)kCGImagePropertyGPSLongitude,
        (__bridge NSString *)kCGImagePropertyGPSLongitudeRef,
    ]];
    if(isfinite(altitude)) {
        NSString *altitudeKey = (__bridge NSString *)kCGImagePropertyGPSAltitude;
        NSString *referenceKey = (__bridge NSString *)kCGImagePropertyGPSAltitudeRef;
        assert(gps[altitudeKey] && fabs([gps[altitudeKey] doubleValue] - fabs(altitude)) < 0.01);
        assert([gps[referenceKey] integerValue] == (altitude < 0 ? 1 : 0));
        [preservedGPS removeObjectsForKeys:@[altitudeKey, referenceKey]];
    }
    [preservedGPS enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
        (void)stop;
        assert([before[gpsKey][key] isEqual:value]);
    }];
    NSString *altitudeKey = (__bridge NSString *)kCGImagePropertyGPSAltitude;
    if(before[gpsKey] && !isfinite(altitude)) assert([gps[altitudeKey] isEqual:before[gpsKey][altitudeKey]]);
    for(NSString *key in @[
        (__bridge NSString *)kCGImagePropertyExifDictionary,
        (__bridge NSString *)kCGImagePropertyOrientation,
        (__bridge NSString *)kCGImagePropertyPixelWidth,
        (__bridge NSString *)kCGImagePropertyPixelHeight,
    ]) assert(before[key] && [before[key] isEqual:after[key]]);
    if(CFEqual(type, CFSTR("public.jpeg"))) assert([jpegCodingData(native) isEqual:jpegCodingData(data)]);
}

static void assertPhoto(NSData *native, CFStringRef type, CLLocationCoordinate2D coordinate) {
    assertPhotoAltitude(native, type, coordinate, NAN);
    for(NSNumber *altitude in @[@-5.25, @0, @175.5])
        assertPhotoAltitude(native, type, coordinate, altitude.doubleValue);
}
static void assertSystemPhoto(NSData *native, CFStringRef type, BOOL gpsEnabled) {
    CLLocationCoordinate2D coordinate = gpsEnabled ? CLLocationCoordinate2DMake(48.86, 2.35) : CLLocationCoordinate2DMake(NAN, NAN);
    NSData *data = SHDWFingerprintProjectPhotoWithTimeZone(native, coordinate, 202, @"18.7.8", nil, nil);
    assert(data != native);
    NSDictionary *before = properties(native, type);
    NSDictionary *after = properties(data, type);
    NSString *tiffKey = (__bridge NSString *)kCGImagePropertyTIFFDictionary;
    NSString *softwareKey = (__bridge NSString *)kCGImagePropertyTIFFSoftware;
    NSMutableDictionary *tiff = [before[tiffKey] mutableCopy];
    tiff[softwareKey] = @"18.7.8";
    assert([tiff isEqual:after[tiffKey]]);
    for(NSString *key in @[(__bridge NSString *)kCGImagePropertyExifDictionary,
        (__bridge NSString *)kCGImagePropertyPixelWidth, (__bridge NSString *)kCGImagePropertyPixelHeight])
        assert([before[key] isEqual:after[key]]);
    NSString *gpsKey = (__bridge NSString *)kCGImagePropertyGPSDictionary;
    if(!gpsEnabled) assert([before[gpsKey] isEqual:after[gpsKey]] || (!before[gpsKey] && !after[gpsKey]));
    if(CFEqual(type, CFSTR("public.jpeg"))) assert([jpegCodingData(native) isEqual:jpegCodingData(data)]);
}
static void assertTimePhoto(CFStringRef type) {
    for(NSArray *sample in @[
        @[@"2026:11:29 08:30:13", @"", @"Europe/London", @"Europe/Paris", @"2026:11:29 09:30:13", @"+01:00"],
        @[@"2026:11:29 09:30:13", @"+01:00", @"America/New_York", @"Europe/Paris", @"2026:11:29 09:30:13", @"+01:00"],
        @[@"2026:11:29 09:30:13", @"+01:00", @"Europe/Paris", @"Europe/London", @"2026:11:29 08:30:13", @"+00:00"],
        @[@"2026:07:01 00:30:13", @"+02:00", @"Europe/Paris", @"Europe/London", @"2026:06:30 23:30:13", @"+01:00"],
        @[@"2026:11:29 08:30:13", @"+00:00", @"Europe/London", @"America/New_York", @"2026:11:29 03:30:13", @"-05:00"],
        @[@"2026:07:01 00:30:13", @"+00:00", @"Europe/London", @"America/New_York", @"2026:06:30 20:30:13", @"-04:00"],
        @[@"2026:03:08 06:59:59", @"+00:00", @"Europe/London", @"America/New_York", @"2026:03:08 01:59:59", @"-05:00"],
        @[@"2026:03:08 07:00:00", @"+00:00", @"Europe/London", @"America/New_York", @"2026:03:08 03:00:00", @"-04:00"],
        @[@"2026:11:01 05:30:00", @"+00:00", @"Europe/London", @"America/New_York", @"2026:11:01 01:30:00", @"-04:00"],
        @[@"2026:11:01 06:30:00", @"+00:00", @"Europe/London", @"America/New_York", @"2026:11:01 01:30:00", @"-05:00"],
        @[@"2026:03:29 00:59:59", @"+00:00", @"Europe/London", @"Europe/Paris", @"2026:03:29 01:59:59", @"+01:00"],
        @[@"2026:03:29 01:00:00", @"+00:00", @"Europe/London", @"Europe/Paris", @"2026:03:29 03:00:00", @"+02:00"],
        @[@"2026:10:25 01:30:00", @"+01:00", @"Europe/London", @"Europe/Paris", @"2026:10:25 02:30:00", @"+02:00"],
        @[@"2026:10:25 01:30:00", @"+00:00", @"Europe/London", @"Europe/Paris", @"2026:10:25 02:30:00", @"+01:00"],
    ]) {
        NSData *native = nativePhotoDetails(type, YES, sample[0], [sample[1] length] ? sample[1] : nil);
        assert(native);
        NSTimeZone *source = [NSTimeZone timeZoneWithName:sample[2]];
        NSTimeZone *target = [NSTimeZone timeZoneWithName:sample[3]];
        NSData *written = SHDWFingerprintProjectPhotoWithTimeZone(native, CLLocationCoordinate2DMake(NAN, NAN), NAN, nil, source, target);
        assert(written != native);
        NSDictionary *before = properties(native, type);
        NSDictionary *after = properties(written, type);
        assert([after[@"{TIFF}"][@"DateTime"] isEqual:sample[4]]);
        for(NSString *key in @[@"DateTimeOriginal", @"DateTimeDigitized"]) assert([after[@"{Exif}"][key] isEqual:sample[4]]);
        for(NSString *key in @[@"OffsetTime", @"OffsetTimeOriginal", @"OffsetTimeDigitized"]) assert([after[@"{Exif}"][key] isEqual:sample[5]]);
        for(NSString *key in @[@"SubsecTimeOriginal", @"SubsecTimeDigitized", @"UserComment"])
            assert([after[@"{Exif}"][key] isEqual:before[@"{Exif}"][key]]);
        assert([before[@"{GPS}"] isEqual:after[@"{GPS}"]]);
        assert([before[@"{TIFF}"][@"Software"] isEqual:after[@"{TIFF}"][@"Software"]]);
        if(CFEqual(type, CFSTR("public.jpeg"))) assert([jpegCodingData(native) isEqual:jpegCodingData(written)]);
        NSData *again = SHDWFingerprintProjectPhotoWithTimeZone(written, CLLocationCoordinate2DMake(NAN, NAN), NAN, nil, source, target);
        assert([properties(again, type)[@"{Exif}"] isEqual:after[@"{Exif}"]]);
    }
}

static void assertHooks(CLLocation *location, CLLocation *invalid, NSData *jpeg,
                        CLLocationCoordinate2D coordinate) {
    SHDWHookSession *session = [SHDWHookSession new];
    pending = [NSMutableArray new];
    configuration = @{@"GPS": @{@"Enabled": @NO}};
    fingerprintData = @{@"GPS": @{@"Latitude": @(coordinate.latitude), @"Longitude": @(coordinate.longitude), @"Altitude": @-5.25}};
    shdw_universal_fingerprint_gps(session, @"app.fixture");
    assert(!installs && !pending.count);
    configuration = @{@"GPS": @{@"Enabled": @YES}};
    NSDictionary *validData = fingerprintData;
    fingerprintData = @{@"GPS": @{@"Latitude": @YES, @"Longitude": @0}};
    shdw_universal_fingerprint_gps(session, @"app.fixture");
    assert(!installs && !pending.count);
    fingerprintData = validData;
    shdw_universal_fingerprint_gps(session, @"app.fixture");
    assert(installs >= 2);

    CLLocationManager *manager = [CLLocationManager new];
    GPSFixtureDelegate *delegate = [GPSFixtureDelegate new];
    NSUInteger beforeDelegate = installs;
    manager.delegate = delegate;
    assert(nativeDelegate == delegate && errno == EDOM && installs == beforeDelegate + 2);
    manager.delegate = delegate;
    assert(installs == beforeDelegate + 2);
    assert(!manager.location && !delegate.latest);
    managerLocation = location;
    CLLocation *actual = manager.location;
    assert(actual != location && actual.coordinate.latitude == coordinate.latitude && errno == EDOM);
    assert(actual.altitude == -5.25);
    SHADOW_INTERNAL_SCOPE { assert(manager.location == location); }

    NSArray *batch = @[location, invalid];
    errno = EDOM;
    [delegate locationManager:manager didUpdateLocations:batch];
    assert(delegate.latest.count == 2 && delegate.latest[0] != location && delegate.latest[1] == invalid);
    assert(delegate.latest[0].coordinate.longitude == coordinate.longitude);
    assert(delegate.latest[0].altitude == -5.25);
    errno = EDOM;
    [delegate locationManager:manager didUpdateToLocation:location fromLocation:invalid];
    assert(delegate.legacyLocation.coordinate.longitude == coordinate.longitude && delegate.oldLocation == invalid);

    assert(!objc_getClass("AVCapturePhoto"));
    Class photoClass = objc_allocateClassPair(NSObject.class, "AVCapturePhoto", 0);
    SEL selector = sel_registerName("fileDataRepresentation");
    assert(class_addMethod(photoClass, selector, (IMP)readNativePhoto, "@@:"));
    objc_registerClassPair(photoClass);
    NSUInteger beforePhoto = installs;
    for(BOOL (^attempt)(SHDWHookSession *) in [pending copy]) {
        if(attempt(session)) [pending removeObject:attempt];
    }
    assert(installs == beforePhoto + 1);
    photoData = jpeg;
    id photo = [photoClass new];
    NSData *(*fileRepresentation)(id, SEL) = (void *)[photo methodForSelector:selector];
    NSData *patched = fileRepresentation(photo, selector);
    assert(patched != jpeg && errno == EDOM);
    NSDictionary *gps = properties(patched, CFSTR("public.jpeg"))[(__bridge NSString *)kCGImagePropertyGPSDictionary];
    assert([gps[(__bridge NSString *)kCGImagePropertyGPSAltitude] doubleValue] == 5.25);
    assert([gps[(__bridge NSString *)kCGImagePropertyGPSAltitudeRef] integerValue] == 1);
    SHADOW_INTERNAL_SCOPE { assert(fileRepresentation(photo, selector) == jpeg); }
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if(argc > 1 && !strcmp(argv[1], "timezone-only")) {
            nativeZone = [NSTimeZone timeZoneWithName:@"America/New_York"];
            Method zoneGetter = class_getClassMethod(NSTimeZone.class, @selector(systemTimeZone));
            IMP originalZoneGetter = method_setImplementation(zoneGetter, (IMP)readNativeZone);
            configuration = @{@"Localization": @{@"TimeZone": @"Europe/Paris"}, @"GPS": @{@"Enabled": @NO}};
            pending = [NSMutableArray new];
            photoData = nativePhotoDetails(CFSTR("public.jpeg"), NO, @"2026:11:29 08:30:13", @"+00:00");
            Class photoClass = objc_allocateClassPair(NSObject.class, "AVCapturePhoto", 0);
            SEL selector = sel_registerName("fileDataRepresentation");
            assert(class_addMethod(photoClass, selector, (IMP)readNativePhoto, "@@:"));
            objc_registerClassPair(photoClass);
            shdw_universal_fingerprint_gps([SHDWHookSession new], @"app.fixture");
            assert(installs == 1);
            id photo = [photoClass new];
            NSData *(*representation)(id, SEL) = (void *)[photo methodForSelector:selector];
            NSData *patched = representation(photo, selector);
            assert(patched != photoData && errno == EDOM);
            NSDictionary *actual = properties(patched, CFSTR("public.jpeg"));
            assert([actual[@"{Exif}"][@"DateTimeOriginal"] isEqual:@"2026:11:29 09:30:13"]);
            assert([actual[@"{Exif}"][@"OffsetTimeOriginal"] isEqual:@"+01:00"]);
            assert([actual[@"{TIFF}"][@"Software"] isEqual:@"16.3"]);
            assert(!actual[@"{GPS}"]);
            nativeZone = [NSTimeZone timeZoneWithName:@"Europe/London"];
            photoData = nativePhotoDetails(CFSTR("public.jpeg"), NO, @"2026:11:29 08:30:13", nil);
            patched = representation(photo, selector);
            actual = properties(patched, CFSTR("public.jpeg"));
            assert([actual[@"{Exif}"][@"DateTimeOriginal"] isEqual:@"2026:11:29 09:30:13"]);
            assert([actual[@"{Exif}"][@"OffsetTimeOriginal"] isEqual:@"+01:00"]);
            method_setImplementation(zoneGetter, originalZoneGetter);
            SHADOW_INTERNAL_SCOPE { assert(representation(photo, selector) == photoData); }
            puts("photo timezone: GPS and system profile disabled, timestamps and offsets aligned");
            return 0;
        }
        if(argc > 1 && !strcmp(argv[1], "system-only")) {
            configuration = @{@"System":@{@"Mode":@"profile"}, @"GPS":@{@"Enabled":@NO}};
            pending = [NSMutableArray new];
            photoData = nativePhoto(CFSTR("public.jpeg"), YES);
            Class photoClass = objc_allocateClassPair(NSObject.class, "AVCapturePhoto", 0);
            SEL selector = sel_registerName("fileDataRepresentation");
            assert(class_addMethod(photoClass, selector, (IMP)readNativePhoto, "@@:"));
            objc_registerClassPair(photoClass);
            shdw_universal_fingerprint_gps([SHDWHookSession new], @"app.fixture");
            assert(installs == 1);
            id photo = [photoClass new];
            NSData *(*representation)(id, SEL) = (void *)[photo methodForSelector:selector];
            NSData *patched = representation(photo, selector);
            assert(patched != photoData && errno == EDOM);
            NSDictionary *actual = properties(patched, CFSTR("public.jpeg"));
            assert([actual[@"{TIFF}"][@"Software"] isEqual:@"18.7.8"]);
            assert([actual[@"{GPS}"] isEqual:properties(photoData, CFSTR("public.jpeg"))[@"{GPS}"]]);
            SHADOW_INTERNAL_SCOPE { assert(representation(photo, selector) == photoData); }
            puts("photo system profile: GPS disabled, version aligned, original GPS and hardware retained");
            return 0;
        }
        CLLocationCoordinate2D coordinate = CLLocationCoordinate2DMake(48.23456, -133.76543);
        CLLocationCoordinate2D original = CLLocationCoordinate2DMake(33.435, 123.42);
        NSDate *timestamp = [NSDate dateWithTimeIntervalSince1970:1234567];
        CLLocationSourceInformation *source = [[CLLocationSourceInformation alloc]
            initWithSoftwareSimulationState:YES andExternalAccessoryState:NO];
        CLLocation *location = [[CLLocation alloc] initWithCoordinate:original altitude:42
            horizontalAccuracy:11 verticalAccuracy:12 course:13 courseAccuracy:14 speed:15
            speedAccuracy:16 timestamp:timestamp sourceInfo:source];
        CLLocation *projected = SHDWGPSProjectLocation(location, coordinate, NAN);
        assert(projected != location && projected.coordinate.latitude == coordinate.latitude &&
               projected.coordinate.longitude == coordinate.longitude);
        assert(location.coordinate.latitude == original.latitude && location.coordinate.longitude == original.longitude);
        assert(projected.altitude == location.altitude && projected.horizontalAccuracy == location.horizontalAccuracy &&
               projected.verticalAccuracy == location.verticalAccuracy && projected.course == location.course &&
               projected.courseAccuracy == location.courseAccuracy && projected.speed == location.speed &&
               projected.speedAccuracy == location.speedAccuracy && [projected.timestamp isEqual:timestamp]);
        assert(projected.sourceInformation.isSimulatedBySoftware == source.isSimulatedBySoftware);
        assert(projected.sourceInformation.isProducedByAccessory == source.isProducedByAccessory);
        assert(SHDWGPSProjectLocation(projected, coordinate, NAN) == projected);
        CLLocation *elevated = SHDWGPSProjectLocation(projected, coordinate, -5.25);
        assert(elevated != projected && elevated.altitude == -5.25 &&
               elevated.coordinate.latitude == coordinate.latitude &&
               elevated.verticalAccuracy == projected.verticalAccuracy);
        assert(SHDWGPSProjectLocation(elevated, coordinate, -5.25) == elevated);
        assert(SHDWGPSProjectLocation(nil, coordinate, NAN) == nil);
        CLLocation *invalid = [[CLLocation alloc] initWithCoordinate:original altitude:0 horizontalAccuracy:-1
            verticalAccuracy:-1 timestamp:timestamp];
        assert(SHDWGPSProjectLocation(invalid, coordinate, NAN) == invalid);

        NSData *unsupported = [@"unrecognized bytes" dataUsingEncoding:NSUTF8StringEncoding];
        assert(SHDWFingerprintProjectPhotoWithTimeZone(unsupported, coordinate, NAN, nil, nil, nil) == unsupported);
        NSData *png = nativePhoto(CFSTR("public.png"), NO);
        assert(png && SHDWFingerprintProjectPhotoWithTimeZone(png, coordinate, NAN, nil, nil, nil) == png);
        NSData *jpeg = nativePhoto(CFSTR("public.jpeg"), YES);
        assert(jpeg);
        assertTimePhoto(CFSTR("public.jpeg"));
        assertPhoto(jpeg, CFSTR("public.jpeg"), coordinate);
        assertSystemPhoto(jpeg, CFSTR("public.jpeg"), YES);
        assertSystemPhoto(jpeg, CFSTR("public.jpeg"), NO);
        assertPhoto(jpeg, CFSTR("public.jpeg"), CLLocationCoordinate2DMake(0, 0));
        assertHooks(location, invalid, jpeg, coordinate);
        assertPhoto(nativePhoto(CFSTR("public.jpeg"), NO), CFSTR("public.jpeg"), coordinate);
        NSData *heic = nativePhoto(CFSTR("public.heic"), YES);
        if(heic) {
            assertTimePhoto(CFSTR("public.heic"));
            assertSystemPhoto(heic, CFSTR("public.heic"), YES);
            assertSystemPhoto(heic, CFSTR("public.heic"), NO);
            assertPhoto(heic, CFSTR("public.heic"), coordinate);
            assertPhoto(nativePhoto(CFSTR("public.heic"), NO), CFSTR("public.heic"), coordinate);
        }
        puts(heic ? "GPS projection passed (JPEG and HEIC)" : "GPS projection passed (JPEG; HEIC encoder unavailable)");
    }
}
'''

with tempfile.TemporaryDirectory() as tempdir:
    temp = Path(tempdir)
    test = temp / "main.m"
    test.write_text(fixture)
    binary = temp / "gps-runtime"
    subprocess.run(
        ["xcrun", "clang", "-fobjc-arc", "-Wall", "-Wextra", "-Werror", "-mmacosx-version-min=12.0",
         "-x", "objective-c", "-I", str(core), "-I", str(policy), "-I", str(headers), str(test),
         str(policy / "FingerprintGPSProjection.m"), str(core / "hooks/Universal/FingerprintGPS.x"),
         "-o", str(binary),
         "-framework", "Foundation", "-framework", "CoreLocation", "-framework", "CoreGraphics",
         "-framework", "ImageIO"],
        check=True,
    )
    subprocess.run([str(binary)], check=True)
    subprocess.run([str(binary), "system-only"], check=True)
    subprocess.run([str(binary), "timezone-only"], check=True)
