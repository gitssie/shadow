#ifndef shadow_fingerprint_battery_h
#define shadow_fingerprint_battery_h

#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonHMAC.h>
#include <math.h>
#include <stdint.h>

static inline double SHDWFingerprintBatteryCoefficientForSeed(id seed) {
    if (![seed isKindOfClass:NSData.class] || [seed length] != 32) return 0.0;
    static const char label[] = "shadow.battery-curve.v1";
    unsigned char digest[32];
    CCHmac(kCCHmacAlgSHA256, [seed bytes], [seed length], label, sizeof(label) - 1, digest);
    uint32_t value = ((uint32_t)digest[0] << 24) | ((uint32_t)digest[1] << 16) |
                     ((uint32_t)digest[2] << 8) | (uint32_t)digest[3];
    return ((double)value / UINT32_MAX) * 1.2 - 0.6;
}

static inline double SHDWFingerprintBatteryCoefficientForData(id data) {
    if (![data isKindOfClass:NSDictionary.class]) return 0.0;
    id value = data[@"BatteryCurveCoefficient"];
    if ([value isKindOfClass:NSNumber.class] &&
        CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID()) {
        double coefficient = [value doubleValue];
        if (isfinite(coefficient) && coefficient >= -0.6 && coefficient <= 0.6)
            return coefficient;
    }
    return SHDWFingerprintBatteryCoefficientForSeed(data[@"InterfaceSeed"]);
}

#endif
