// Index operations are advisory; original manifests retain operation authority.
static NSMutableDictionary *IndexEntryFromManifest(NSDictionary *manifest) {
  NSMutableDictionary *entry = SHDWAppStateCatalogEntry(manifest, NULL);
  entry[@"bundleID"] = manifest[@"bundleID"];
  entry[@"appleRelayEmail"] = AppleRelayAddress(manifest[@"appleRelayEmail"]);
  entry[@"icloudAppleID"] = ICloudAppleID(manifest[@"icloudAppleID"]);
  return entry;
}
+ (BOOL)validateCatalogQuery:(NSDictionary *)query error:(NSError **)error {
  NSString *reason = SHDWAppStateCatalogQueryError(query);
  return reason ? FailCode(error, @"invalid_request", reason) : YES;
}
- (SHDWAppStateIndex *)openIndex {
  if (self.indexOperationDirectory.index)
    return self.indexOperationDirectory.index;
  return [[SHDWAppStateIndex alloc] initWithRoot:self.root
                                        ownerUID:self.ownerUID
                                        ownerGID:self.ownerGID
                                           error:NULL];
}
- (BOOL)prepareIndexMutation:(SHDWStateDirectory *)directory
                       error:(NSError **)error {
  if (directory.indexMutationStarted)
    return YES;
  if (![directory.index markMigrationRequired:error])
    return NO;
  directory.indexMutationStarted = YES;
  return YES;
}
- (void)finishIndexDirectory:(SHDWStateDirectory *)directory
                     failure:(NSError *)failure {
  if (directory.index && directory.indexMutationStarted &&
      directory.indexWasComplete && directory.indexCanCommit &&
      !directory.indexWritesFailed && !failure)
    [directory.index markConsistent:NULL];
  [directory releaseLock];
  [directory.index close];
  directory.index = nil;
  if (self.indexOperationDirectory == directory)
    self.indexOperationDirectory = nil;
}
- (void)recordIndexStatus:(NSString *)status
                   bundle:(NSString *)bundle
                     idfv:(NSString *)idfv {
  if (!idfv.length)
    return;
  SHDWAppStateIndex *index = nil;
  @try {
    index = [self openIndex];
    if (![index setStatus:status bundle:bundle idfv:idfv error:NULL])
      self.indexOperationDirectory.indexWritesFailed = YES;
  } @catch (__unused NSException *exception) {
    self.indexOperationDirectory.indexWritesFailed = YES;
  } @finally {
    if (index != self.indexOperationDirectory.index)
      [index close];
  }
}
- (void)recordIndexManifest:(NSDictionary *)manifest
                fingerprint:(NSDictionary *)fingerprint
                     status:(NSString *)status {
  SHDWAppStateIndex *index = nil;
  @try {
    index = [self openIndex];
    if (!index)
      return;
    NSError *failure = nil;
    NSDictionary *previous = [index entryForBundle:manifest[@"bundleID"]
                                              idfv:manifest[@"idfv"]
                                             error:&failure];
    if (!previous || failure) {
      self.indexOperationDirectory.indexWritesFailed = YES;
      return;
    }
    if (!fingerprint && !previous.count) {
      if (self.indexOperationDirectory.indexWasComplete)
        self.indexOperationDirectory.indexWritesFailed = YES;
      return;
    }
    NSMutableDictionary *entry = IndexEntryFromManifest(manifest);
    if (fingerprint) {
      entry[@"Fingerprint_Data"] = fingerprint[@"data"];
      if ([NSJSONSerialization isValidJSONObject:fingerprint[@"configuration"]])
        entry[@"Fingerprint_Config"] = fingerprint[@"configuration"];
    } else {
      entry[@"Fingerprint_Data"] = previous[@"Fingerprint_Data"];
      entry[@"Fingerprint_Config"] = previous[@"Fingerprint_Config"];
    }
    entry[@"status"]=status ?: previous[@"status"] ?: SHDWBackupStatusBackedUp;
    if (![index upsertEntry:entry error:NULL])
      self.indexOperationDirectory.indexWritesFailed = YES;
  } @catch (__unused NSException *exception) {
    self.indexOperationDirectory.indexWritesFailed = YES;
  } @finally {
    if (index != self.indexOperationDirectory.index)
      [index close];
  }
}
- (void)removeIndexBundle:(NSString *)bundle idfv:(NSString *)idfv {
  SHDWAppStateIndex *index = nil;
  @try {
    index = [self openIndex];
    if (![index deleteBundle:bundle idfv:idfv error:NULL])
      self.indexOperationDirectory.indexWritesFailed = YES;
  } @catch (__unused NSException *exception) {
    self.indexOperationDirectory.indexWritesFailed = YES;
  } @finally {
    if (index != self.indexOperationDirectory.index)
      [index close];
  }
}
- (NSDictionary *)indexEntry:(NSString *)bundle
                        idfv:(NSString *)idfv
                   directory:(SHDWStateDirectory *)directory
                    previous:(NSDictionary *)previous {
  NSError *failure = nil;
  NSDictionary *manifest = [self previousActiveManifest:bundle idfv:idfv directory:directory error:&failure];
  NSMutableDictionary *entry;
  if (manifest) {
    entry = IndexEntryFromManifest(manifest);
    NSString *path =
        [[directory.path stringByAppendingPathComponent:@"snapshots"]
            stringByAppendingPathComponent:
                [idfv stringByAppendingPathComponent:@"state.tar.zst"]];
    NSDictionary *payloads =
        [SHDWStateArchive readPayloadsAtPath:path
                                        info:manifest[@"stateArchiveInfo"]
                                       names:@[ IdentityPayload ]
                                       error:&failure];
    id identity = payloads[IdentityPayload]
                      ? [NSPropertyListSerialization
                            propertyListWithData:payloads[IdentityPayload]
                                         options:NSPropertyListImmutable
                                          format:NULL
                                           error:&failure]
                      : nil;
    if ([identity isKindOfClass:NSDictionary.class] &&
        [identity[@"data"] isKindOfClass:NSDictionary.class] &&
        [identity[@"configuration"] isKindOfClass:NSDictionary.class] &&
        Same(identity[@"data"][@"VendorIdentifier"], idfv)) {
      entry[@"Fingerprint_Data"] = identity[@"data"];
      if ([NSJSONSerialization isValidJSONObject:identity[@"configuration"]])
        entry[@"Fingerprint_Config"] = identity[@"configuration"];
    }
  } else {
    struct stat st;
    NSDate *date = [NSDate dateWithTimeIntervalSince1970:0];
    if (!fstatat(directory.snapshots, idfv.fileSystemRepresentation, &st,
                 AT_SYMLINK_NOFOLLOW))
      date = [NSDate dateWithTimeIntervalSince1970:st.st_mtimespec.tv_sec];
    entry = [@{
      @"bundleID" : bundle,
      @"idfv" : idfv,
      @"title" : idfv,
      @"note" : @"",
      @"date" : date,
      @"version" : @"",
      @"build" : @"",
      @"owner" : @"phone",
      @"size" : @0
    } mutableCopy];
  }
  entry[@"status"] = previous[@"status"] ?: SHDWBackupStatusBackedUp;
  return entry;
}
- (NSDictionary *)decorateIndexEntry:(NSDictionary *)entry
                             pending:(NSDictionary *)pending
                             current:(NSString *)current
                           directory:(SHDWStateDirectory *)directory {
  NSMutableDictionary *item = [entry mutableCopy];
  [item removeObjectForKey:@"Fingerprint_Data"];
  if (ResetParking(pending) && Same(pending[@"idfv"], item[@"idfv"])) return ResetRecoveryEntry(pending);
  BOOL importing = StateImportPending(pending);
  BOOL source = !importing && Same(pending[@"idfv"], item[@"idfv"]);
  item[@"restorePending"] = @(pending.count > 0 && !importing);
  item[@"recoverySource"] = @(source);
  item[@"resetPending"] = @(source && [pending[@"resetRecovery"] boolValue] &&
                            !Same(pending[@"phase"], @"identity-committed"));
  item[@"finalizationPending"] =
      @(source &&
        [@[ @"identity-pending", @"identity-committed" ]
            containsObject:pending[@"phase"]] &&
        (![pending[@"resetRecovery"] boolValue] ||
         Same(pending[@"phase"], @"identity-committed")));
  BOOL safe = [item[@"version"] length] &&
              Same(item[@"idfv"], UUIDValue(item[@"idfv"]));
  int fd = safe ? openat(directory.snapshots,
                         [item[@"idfv"] fileSystemRepresentation],
                         O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                : -1;
  struct stat info;
  safe = safe && fd >= 0 && !fstat(fd, &info) &&
         PrivateNode(info, YES, self.ownerUID, self.ownerGID);
  BOOL activeWithoutBackup = NO;
  if (safe) {
    SHDWDataLayout layout = SHDWReadDataLayout(fd, &info);
    BOOL metadataOnly = layout == SHDWDataInvalid && RotationMetadataOnly(fd);
    activeWithoutBackup = metadataOnly && !source && Same(current, item[@"idfv"]);
    safe = (metadataOnly && ((source && RotationPending(pending)) || activeWithoutBackup)) ||
           (layout != SHDWDataInvalid &&
            PrivateNode(info, layout == SHDWDataDirectory, self.ownerUID, self.ownerGID));
  }
  for (NSString *name in
       @[ @"manifest.plist", @"state.tar.zst" ])
    if (safe && (fstatat(fd, name.fileSystemRepresentation, &info,
                         AT_SYMLINK_NOFOLLOW) ||
                 !PrivateNode(info, NO, self.ownerUID, self.ownerGID)))
      safe = NO;
  if (fd >= 0)
    close(fd);
  if (safe && activeWithoutBackup) {
    item[@"activeWithoutBackup"] = @YES;
  }
  if (!safe || (importing && Same(pending[@"idfv"], item[@"idfv"]))) {
    item[@"unavailable"] = @YES;
    item[@"error"] = importing && Same(pending[@"idfv"], item[@"idfv"])
                         ? @"State import is incomplete." : @"Snapshot is unavailable.";
  }
  if (source && pending[@"phase"])
    item[@"status"] = pending[@"phase"];
  else if ([@[
             SHDWBackupStatusBackingUp, SHDWBackupStatusResetting,
             SHDWBackupStatusRestoring, SHDWBackupStatusIdentityPending,
             SHDWBackupStatusIdentityCommitted
           ] containsObject:item[@"status"]])
    item[@"status"] = SHDWBackupStatusBackedUp;
  return item;
}
// One upgrade transaction backfills every existing application's saved
// identities. A completed migration is never repeated by searches, pages or
// ordinary refresh.
- (BOOL)migrateIndex:(SHDWAppStateIndex *)index error:(NSError **)error {
  if (!index.requiresMigration)
    return YES;
  int root =
      openat(self.rootFD, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
  if (root < 0)
    return POSIXFail(error, @"Cannot open backup index migration source.");
  DIR *apps = fdopendir(root);
  if (!apps) {
    close(root);
    return POSIXFail(error, @"Cannot enumerate backup index migration source.");
  }
  NSMutableArray *bundles = [NSMutableArray new];
  BOOL complete = NO;
  if (![index beginMigration:error]) {
    closedir(apps);
    return NO;
  }
  @try {
    for (;;) {
      errno = 0;
      struct dirent *record = readdir(apps);
      if (!record) {
        if (errno)
          return POSIXFail(error,
                           @"Cannot enumerate existing application backups.");
        break;
      }
      NSString *bundle = @(record->d_name);
      if ([bundle hasPrefix:@"."] || !BundleValue(bundle))
        continue;
      struct stat st;
      if (fstatat(self.rootFD, record->d_name, &st, AT_SYMLINK_NOFOLLOW))
        return POSIXFail(error,
                         @"Cannot inspect existing application backups.");
      if (S_ISDIR(st.st_mode))
        [bundles addObject:bundle];
    }
    for (NSString *bundle in
         [bundles sortedArrayUsingSelector:@selector(compare:)]) {
      SHDWStateDirectory *source = [self directory:bundle
                                            create:NO
                                         exclusive:NO
                                           missing:NULL
                                             error:error];
      if (!source)
        return NO;
      DIR *snapshots = NULL;
      @try {
        snapshots = fdopendir(dup(source.snapshots));
        if (!snapshots)
          return POSIXFail(error, @"Cannot enumerate existing snapshots.");
        NSDictionary *pending = [self pending:source error:error];
        if (!pending) return NO;
        NSSet *previousIDs = [index identifiersForBundle:bundle error:error];
        if (!previousIDs)
          return NO;
        NSMutableSet *found = [NSMutableSet new];
        for (;;) {
          errno = 0;
          struct dirent *record = readdir(snapshots);
          if (!record) {
            if (errno)
              return POSIXFail(error, @"Cannot enumerate existing snapshots.");
            break;
          }
          NSString *idfv = @(record->d_name);
          if (!Same(idfv, UUIDValue(idfv)))
            continue;
          [found addObject:idfv];
          if (StateImportPending(pending) && Same(pending[@"idfv"], idfv)) continue;
          NSDictionary *previous =
              [index entryForBundle:bundle idfv:idfv error:error];
          if (error && *error)
            return NO;
          NSDictionary *entry = [self indexEntry:bundle
                                            idfv:idfv
                                       directory:source
                                        previous:previous];
          if (![index upsertEntry:entry error:error])
            return NO;
        }
        for (NSString *idfv in previousIDs)
          if (![found containsObject:idfv] &&
              ![index deleteBundle:bundle idfv:idfv error:error])
            return NO;
        if (![self checkDirectory:source error:error])
          return NO;
      } @finally {
        if (snapshots)
          closedir(snapshots);
        [source releaseLock];
      }
    }
    complete = [self checkRoot:error] && [index completeMigration:error];
    return complete;
  } @finally {
    closedir(apps);
    if (!complete)
      [index cancelMigration];
  }
}
- (NSDictionary *)backupOverviewBundle:(NSString *)bundleID error:(NSError **)error {
  if (error) *error = nil;
  if (!BundleValue(bundleID)) {
    FailCode(error, @"invalid_request", @"Invalid application identifier.");
    return nil;
  }
  if (![self checkRoot:error]) return nil;
  SHDWAppStateIndex *index = [[SHDWAppStateIndex alloc] initWithRoot:self.root
      ownerUID:self.ownerUID ownerGID:self.ownerGID error:error];
  @try {
    if (!index || ![self migrateIndex:index error:error]) return nil;
    return [index backupOverviewForBundle:bundleID error:error];
  } @finally {
    [index close];
  }
}
// All context and an optional page come from the same directory lock and journal.
- (NSDictionary *)readCatalogForBundle:(NSString *)bundleID
                             pageQuery:(NSDictionary *)query
                          selectedIDFV:(NSString *)selected
                                 error:(NSError **)error {
  SHDWStateDirectory *directory = nil;
  SHDWAppStateIndex *index = nil;
  @try {
    if (!BundleValue(bundleID) || ![self checkRoot:error]) {
      if (error && !*error)
        FailCode(error, @"invalid_request", @"Invalid application identifier.");
      return nil;
    }
    index =
        [[SHDWAppStateIndex alloc] initWithRoot:self.root
                                       ownerUID:self.ownerUID
                                       ownerGID:self.ownerGID
                               rebuildIfCorrupt:[query[@"refresh"] boolValue]
                                          error:error];
    if (!index || ![self migrateIndex:index error:error])
      return nil;
    BOOL missing = NO;
    directory = [self directory:bundleID
                         create:NO
                      exclusive:NO
                        missing:&missing
                          error:error];
    if (!directory && !missing)
      return nil;
    NSString *current = self.currentIdentityProvider
                            ? UUIDValue(self.currentIdentityProvider(bundleID))
                            : nil;
    NSMutableDictionary *result = SHDWEmptyCatalogState(current, query, selected != nil);
    if (missing) return result;
    NSDictionary *pending = [self pending:directory error:error];
    if (!pending) return nil;
    if (query) {
      NSDictionary *page = [index queryBundle:bundleID query:query currentIDFV:current error:error];
      if (!page) return nil;
      NSMutableArray *items = [NSMutableArray arrayWithCapacity:[page[@"items"] count]];
      for (NSDictionary *entry in page[@"items"]) {
        NSDictionary *item = [self decorateIndexEntry:entry pending:pending current:current directory:directory];
        [items addObject:item];
        if (Same(current, item[@"idfv"])) result[@"currentSnapshot"] = item;
        if ([item[@"recoverySource"] boolValue]) result[@"recoverySnapshot"] = item;
      }
      [result addEntriesFromDictionary:page];
      result[@"items"] = items;
    }

    // A filter or a later page can exclude either context row.
    if (current && ![result[@"currentSnapshot"] count]) {
      NSDictionary *active = [index summaryForBundle:bundleID idfv:current error:error];
      if (!active) return nil;
      if (active.count)
        result[@"currentSnapshot"] = [self decorateIndexEntry:active pending:pending current:current directory:directory];
    }
    if (pending.count && !StateImportPending(pending)) {
      NSString *sourceID = pending[@"idfv"];
      result[@"restorePending"] = @YES;
      if (ResetParking(pending)) {
        result[@"recoverySnapshot"] = ResetRecoveryEntry(pending);
      } else if (Same(sourceID, result[@"currentSnapshot"][@"idfv"])) {
        result[@"recoverySnapshot"] = result[@"currentSnapshot"];
      } else if (!result[@"recoverySnapshot"]) {
        NSDictionary *source = [index summaryForBundle:bundleID idfv:sourceID error:error];
        if (!source) return nil;
        if (!source.count) source = [self indexEntry:bundleID idfv:sourceID directory:directory previous:nil];
        result[@"recoverySnapshot"] = [self decorateIndexEntry:source pending:pending current:current directory:directory];
      }
    }
    if (selected) {
      if (Same(selected, result[@"recoverySnapshot"][@"idfv"])) {
        result[@"selectedSnapshot"] = result[@"recoverySnapshot"];
      } else if (Same(selected, current)) {
        result[@"selectedSnapshot"] = result[@"currentSnapshot"];
      } else {
        NSDictionary *entry = [index summaryForBundle:bundleID idfv:selected error:error];
        if (!entry) return nil;
        if (entry.count)
          result[@"selectedSnapshot"] = [self decorateIndexEntry:entry pending:pending current:current directory:directory];
      }
    }
    return [self checkDirectory:directory error:error] ? result : nil;
  } @finally {
    [index close];
    [directory releaseLock];
  }
}

- (NSDictionary *)queryCatalogBundle:(NSString *)bundleID query:(NSDictionary *)query error:(NSError **)error {
  if (error) *error = nil;
  if (![self.class validateCatalogQuery:query error:error]) return nil;
  return [self readCatalogForBundle:bundleID pageQuery:query selectedIDFV:nil error:error];
}

- (NSDictionary *)environmentStateForBundle:(NSString *)bundleID selectedIDFV:(NSString *)idfv error:(NSError **)error {
  if (error) *error = nil;
  NSString *selected = UUIDValue(idfv);
  if (idfv && !selected) {
    FailCode(error, @"invalid_request", @"Invalid backup identity.");
    return nil;
  }
  return [self readCatalogForBundle:bundleID pageQuery:nil selectedIDFV:selected error:error];
}

- (NSDictionary *)backupDetailBundle:(NSString *)bundleID idfv:(NSString *)idfv error:(NSError **)error {
  if (error) *error = nil;
  NSString *identity = UUIDValue(idfv);
  if (!BundleValue(bundleID) || !identity || ![self checkRoot:error]) {
    if (error && !*error) FailCode(error, @"invalid_request", @"Invalid backup identity.");
    return nil;
  }
  SHDWAppStateIndex *index = [[SHDWAppStateIndex alloc] initWithRoot:self.root ownerUID:self.ownerUID ownerGID:self.ownerGID error:error];
  SHDWStateDirectory *directory = nil;
  @try {
    if (!index || ![self migrateIndex:index error:error]) return nil;
    BOOL missing = NO;
    directory = [self directory:bundleID create:NO exclusive:NO missing:&missing error:error];
    if (!directory) {
      if (missing) FailCode(error, @"snapshot_unavailable", @"Snapshot is unavailable.");
      return nil;
    }
    NSDictionary *pending = [self pending:directory error:error];
    if (!pending) return nil;
    NSDictionary *entry = [index entryForBundle:bundleID idfv:identity rawData:YES error:error];
    if (!entry.count) {
      if (error && !*error) FailCode(error, @"snapshot_unavailable", @"Snapshot is unavailable.");
      return nil;
    }
    NSString *current = self.currentIdentityProvider ? UUIDValue(self.currentIdentityProvider(bundleID)) : nil;
    NSMutableDictionary *result = [[self decorateIndexEntry:entry pending:pending current:current directory:directory] mutableCopy];
    if (entry[@"Fingerprint_Data"]) result[@"Fingerprint_Data"] = entry[@"Fingerprint_Data"];
    return [self checkDirectory:directory error:error] ? result : nil;
  } @finally {
    [directory releaseLock];
    [index close];
  }
}
