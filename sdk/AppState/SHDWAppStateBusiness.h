#pragma once
#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#include <math.h>

static inline NSArray<NSString *> *SHDWAppStateBusinessStatuses(void) {
  return @[
    @"unset", @"listing", @"listed", @"ordered", @"printed", @"shipped",
    @"awaiting_inspection", @"withdrawing", @"completed", @"item_verification", @"dead"
  ];
}

// A business edit replaces these fields together. Omitting orderedAt clears it.
static inline NSString *SHDWAppStateBusinessError(id business) {
  if (![business isKindOfClass:NSDictionary.class])
    return @"Invalid backup business information.";
  for (id key in business)
    if (![@[@"businessStatus", @"orderedAt", @"businessNote"] containsObject:key])
      return @"Unknown backup business field.";
  if (![SHDWAppStateBusinessStatuses() containsObject:business[@"businessStatus"] ?: NSNull.null])
    return @"Invalid backup business status.";
  if (![business[@"businessNote"] isKindOfClass:NSString.class] ||
      [business[@"businessNote"] length] > 1000)
    return @"Business notes must be 1000 characters or fewer.";
  id orderedAt = business[@"orderedAt"];
  if (orderedAt &&
      (![orderedAt isKindOfClass:NSNumber.class] ||
       CFGetTypeID((__bridge CFTypeRef)orderedAt) == CFBooleanGetTypeID() ||
       !isfinite([orderedAt doubleValue]) || [orderedAt doubleValue] <= 0))
    return @"Invalid order date.";
  return nil;
}
