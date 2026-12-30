#pragma once
#import <Foundation/Foundation.h>

static inline NSDictionary *StateExternalSummary(NSDictionary *row) {
    NSMutableDictionary *summary = [row mutableCopy] ?: [NSMutableDictionary new];
    [summary removeObjectForKey:@"Fingerprint_Data"];
    return summary;
}
static inline NSDictionary *StateExternalContext(NSDictionary *state, NSString *bundle) {
    return @{@"bundle_id":bundle, @"current_idfv":state[@"currentIDFV"] ?: @"",
             @"restore_pending":state[@"restorePending"] ?: @NO,
             @"current_snapshot":StateExternalSummary(state[@"currentSnapshot"]),
             @"recovery_snapshot":StateExternalSummary(state[@"recoverySnapshot"])};
}
static inline NSDictionary *StateExternalPage(NSDictionary *page, NSString *bundle) {
    NSMutableDictionary *result = [StateExternalContext(page, bundle) mutableCopy];
    NSMutableArray *items = [NSMutableArray new];
    for (NSDictionary *entry in page[@"items"]) [items addObject:StateExternalSummary(entry)];
    result[@"backups"] = items;
    result[@"total"] = page[@"total"] ?: @0;
    result[@"next_offset"] = page[@"nextOffset"] ?: @0;
    result[@"has_more"] = page[@"hasMore"] ?: @NO;
    return result;
}
