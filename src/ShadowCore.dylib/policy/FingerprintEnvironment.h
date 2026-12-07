#ifndef SHDW_FINGERPRINT_ENVIRONMENT_H
#define SHDW_FINGERPRINT_ENVIRONMENT_H

#include <math.h>

static inline double SHDWFingerprintBrightness(double current, double scale) {
    if (!(current >= 0.0 && current <= 1.0)) return current;
    return fmin(current * scale, 1.0);
}

typedef struct {
    float level;
    int hasLevel;
} SHDWFingerprintBattery;

static inline float SHDWFingerprintBatteryUpdate(
    SHDWFingerprintBattery *battery, double coefficient, float current) {
    if(current >= 0.0f && current <= 1.0f) {
        if(!isfinite(coefficient) || coefficient < -0.6 || coefficient > 0.6)
            coefficient = 0.0;
        double real = current;
        double level = real + coefficient * real * (1.0 - real);
        // Keep float representation error from moving an exact percentage across a threshold.
        battery->level = (float)(round(level * 1000000.0) / 1000000.0);
        battery->hasLevel = 1;
    }
    return battery->hasLevel ? battery->level : -1.0f;
}

#endif
