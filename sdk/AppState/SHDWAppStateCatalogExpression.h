#pragma once
#import "SHDWAppStateBusiness.h"

// Only these catalogue fields can become identifiers. Keep storage-specific
// projections (e.g. the region JSON path) in the index, not in the wire format.
static inline BOOL SHDWCatalogArgumentMatches(NSString *field, id value) {
  if ([field isEqual:@"owner"])
    return [@[@"rv", @"phone"] containsObject:value];
  if ([field isEqual:@"businessStatus"])
    return [SHDWAppStateBusinessStatuses() containsObject:value];
  if ([@[@"date", @"orderedAt", @"businessUpdatedAt", @"size"] containsObject:field]) {
    if (![value isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID() ||
        !isfinite([value doubleValue]))
      return NO;
    return ![field isEqual:@"size"] ||
           ([value doubleValue] == [value longLongValue] && [value longLongValue] >= 0);
  }
  return [@[@"idfv", @"title", @"note", @"version", @"build", @"region",
            @"status", @"businessNote"] containsObject:field] &&
         [value isKindOfClass:NSString.class] && [value length] <= 1000;
}

// A group contains comparisons joined by AND/OR. Parse the entire input even
// when the caller only needs validation. Never pass the original text to SQLite.
static inline NSString *SHDWAppStateCatalogExpressionError(
    id expression, id args, NSMutableArray<NSString *> *tokens) {
  if (!expression && !args)
    return nil;
  if (![expression isKindOfClass:NSString.class] || [expression length] > 2048 ||
      ![args isKindOfClass:NSArray.class] || [args count] > 32)
    return @"Invalid backup expression or arguments.";

  NSScanner *scanner = [NSScanner scannerWithString:expression];
  NSCharacterSet *letters = [NSCharacterSet characterSetWithCharactersInString:
      @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"];
  NSCharacterSet *operators = [NSCharacterSet characterSetWithCharactersInString:@"=!<>"];
  NSString *invalid = @"Invalid backup filter expression.";
  NSUInteger depth = 0, index = 0, predicates = 0;
  while (YES) {
    while ([scanner scanString:@"(" intoString:NULL]) {
      if (++depth > 8)
        return invalid;
      [tokens addObject:@"("];
    }
    NSString *field = nil;
    if (++predicates > 32 || ![scanner scanCharactersFromSet:letters intoString:&field])
      return invalid;
    [tokens addObject:field];
    NSString *op = nil;
    if ([scanner scanCharactersFromSet:operators intoString:&op]) {
      if (![@[@"=", @"!=", @"<>", @"<", @"<=", @">", @">="] containsObject:op] ||
          ![scanner scanString:@"?" intoString:NULL])
        return invalid;
      if (index >= [args count] || !SHDWCatalogArgumentMatches(field, args[index]))
        return @"Invalid backup filter field or argument.";
      index++;
      [tokens addObject:op];
      [tokens addObject:@"?"];
    } else {
      // Only nullable summary fields support null tests. They consume no value.
      if (![@[@"region", @"orderedAt", @"businessUpdatedAt"] containsObject:field] ||
          ![scanner scanCharactersFromSet:letters intoString:&op] ||
          ![op.uppercaseString isEqual:@"IS"])
        return invalid;
      NSString *word = nil;
      if (![scanner scanCharactersFromSet:letters intoString:&word])
        return invalid;
      BOOL negate = [word.uppercaseString isEqual:@"NOT"];
      if (negate && ![scanner scanCharactersFromSet:letters intoString:&word])
        return invalid;
      if (![word.uppercaseString isEqual:@"NULL"])
        return invalid;
      [tokens addObject:negate ? @"IS NOT NULL" : @"IS NULL"];
    }
    while ([scanner scanString:@")" intoString:NULL]) {
      if (!depth)
        return invalid;
      depth--;
      [tokens addObject:@")"];
    }
    if (scanner.isAtEnd)
      break;
    NSString *join = nil;
    if (![scanner scanCharactersFromSet:letters intoString:&join] ||
        ![@[@"AND", @"OR"] containsObject:join.uppercaseString])
      return invalid;
    [tokens addObject:join.uppercaseString];
  }
  if (depth || index != [args count])
    return invalid;
  return nil;
}
