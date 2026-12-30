#import <Foundation/Foundation.h>

static inline BOOL SHDWBackupPhoneOwned(NSDictionary *snapshot) {
    return [(snapshot[@"owner"] ?: @"phone") isEqual:@"phone"];
}
static inline BOOL SHDWBackupCanDelete(NSDictionary *snapshot) {
    return SHDWBackupPhoneOwned(snapshot) && ![snapshot[@"restorePending"] boolValue] &&
        [snapshot[@"businessStatus"] isEqual:@"dead"];
}
static inline BOOL SHDWBackupNeedsReview(NSError *error) {
    return [error.userInfo[@"outcomeUnknown"] boolValue] || [error.userInfo[@"errorCode"] isEqual:@"outcome_unknown"] ||
           [error.userInfo[@"stateMayBePartial"] boolValue];
}
static inline NSString *SHDWBackupPromptBlockReason(NSDictionary *state, NSString *expectedIDFV, NSError *operationError) {
    if (!state) return @"Backup unavailable";
    if ([state[@"restorePending"] boolValue]) return @"Finish the interrupted operation in Backups before cleaning.";
    if (expectedIDFV && ![expectedIDFV isEqual:state[@"currentIDFV"]])
        return @"The current environment changed. Close this window and check Backups.";
    if (SHDWBackupNeedsReview(operationError) || operationError.userInfo[@"backupIDFV"])
        return @"Check the backup before cleaning again.";
    if (!SHDWBackupPhoneOwned(state[@"currentSnapshot"])) return @"Controlled by RV";
    if ([state[@"currentSnapshot"][@"unavailable"] boolValue]) return @"Backup unavailable";
    return nil;
}
static inline BOOL SHDWBackupCanCleanDirectly(NSDictionary *state, BOOL hasProfile) {
    if (!state || [state[@"restorePending"] boolValue] || ![state[@"currentSnapshot"] isKindOfClass:NSDictionary.class] ||
        [state[@"currentSnapshot"] count]) return NO;
    NSString *identity = state[@"currentIDFV"];
    if (![identity isKindOfClass:NSString.class]) return NO;
    return identity.length ? [[NSUUID alloc] initWithUUIDString:identity] != nil : !hasProfile;
}
static inline BOOL SHDWBackupFinalizationOnly(NSDictionary *snapshot, BOOL sameIDFV) {
    return sameIDFV && ![snapshot[@"unavailable"] boolValue] &&
        [snapshot[@"recoverySource"] boolValue] && [snapshot[@"finalizationPending"] boolValue];
}
static inline NSString *SHDWBackupRestoreBlockReason(NSDictionary *snapshot, BOOL sameIDFV) {
    if (![snapshot[@"idfv"] isKindOfClass:NSString.class] || ![snapshot[@"idfv"] length] ||
        [snapshot[@"unavailable"] boolValue]) return @"Backup unavailable";
    if (!SHDWBackupPhoneOwned(snapshot)) return @"Controlled by RV";
    if ([snapshot[@"restorePending"] boolValue] && ![snapshot[@"recoverySource"] boolValue])
        return @"Retry the pending source without saving the incomplete current state.";
    BOOL interruptedReset = [snapshot[@"recoverySource"] boolValue] && [snapshot[@"resetPending"] boolValue];
    if ([snapshot[@"activeWithoutBackup"] boolValue] ||
        (sameIDFV && !SHDWBackupFinalizationOnly(snapshot, sameIDFV) && !interruptedReset))
        return @"This backup belongs to the current IDFV and cannot be restored.";
    return nil;
}
static inline BOOL SHDWBackupCanRestore(NSDictionary *snapshot, BOOL sameIDFV) {
    return !SHDWBackupRestoreBlockReason(snapshot, sameIDFV);
}
