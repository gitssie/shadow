#pragma once
#import <Foundation/Foundation.h>

// Private transport shared by the SDK and Manager. The public SDK still builds
// from SHDWAppStateClient.m alone.
typedef struct {
    NSTimeInterval timeout;
    NSUInteger frameLimit;
    BOOL acceptsProgress;
    BOOL mutating;
    BOOL partialOnInterruption;
} SHDWHelperOptions;

typedef NS_ENUM(NSInteger, SHDWHelperFailure) {
    SHDWHelperStartFailed = 3,
    SHDWHelperInterrupted,
    SHDWHelperRejected,
};

__attribute__((visibility("hidden")))
BOOL SHDWHelperAvailable(NSString *path);
__attribute__((visibility("hidden")))
NSDictionary *SHDWRunHelper(NSString *path, NSArray<NSString *> *arguments, NSData *inputData,
                            SHDWHelperOptions options, void (^progress)(NSDictionary *), NSError **error);
