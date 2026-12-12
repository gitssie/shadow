static BOOL RotationLeaf(NSString *name) {
    return PlainString(name) && ![name containsString:@"/"] && ![name isEqual:@"."] &&
           ![name isEqual:@".."] && [name rangeOfString:[NSString stringWithFormat:@"%C", (unichar)0]].location == NSNotFound;
}

static NSArray *RotationNames(int fd, NSError **error) {
    int scan = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    DIR *stream = scan < 0 ? NULL : fdopendir(scan);
    if (!stream) { if (scan >= 0) close(scan); POSIXFail(error, @"Cannot enumerate rotation data."); return nil; }
    NSMutableArray *names = [NSMutableArray new];
    @try {
        for (;;) {
            errno = 0;
            struct dirent *entry = readdir(stream);
            if (!entry) {
                if (errno) { POSIXFail(error, @"Cannot finish enumerating rotation data."); return nil; }
                return names;
            }
            if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
            NSString *name = [[NSString alloc] initWithUTF8String:entry->d_name];
            if (!RotationLeaf(name)) { Fail(error, @"Invalid rotation entry name."); return nil; }
            [names addObject:name];
        }
    } @finally { closedir(stream); }
}

static NSArray *RotationPin(SHDWDirectoryEntry entry) {
    return entry.present ? @[@(entry.device), @(entry.inode), @(entry.type),
                             @(entry.birth.tv_sec), @(entry.birth.tv_nsec)] : @[];
}

static BOOL ReadRotationPin(id value, SHDWDirectoryEntry *entry) {
    if (![value isKindOfClass:NSArray.class] || ([value count] != 0 && [value count] != 5)) return NO;
    *entry = (SHDWDirectoryEntry){0};
    if (![value count]) return YES;
    for (id part in value) if (![part isKindOfClass:NSNumber.class]) return NO;
    mode_t type = [value[2] unsignedShortValue];
    long nsec = [value[4] longValue];
    if ((type != S_IFDIR && type != S_IFREG && type != S_IFLNK) || nsec < 0 || nsec >= 1000000000) return NO;
    *entry = (SHDWDirectoryEntry){.present = true, .device = [value[0] intValue],
        .inode = [value[1] unsignedLongLongValue], .type = type,
        .birth = {.tv_sec = [value[3] longLongValue], .tv_nsec = nsec}};
    return YES;
}

static BOOL RotationRenameAllowed(int fd, NSString *name, NSError **error) {
    struct stat st;
    if (fstat(fd, &st)) return POSIXFail(error, @"Cannot inspect rotation parent.");
    unsigned long restricted = UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND;
    if (st.st_flags & restricted) return Fail(error, @"A rotation parent disallows renames.");
    if (fstatat(fd, name.fileSystemRepresentation, &st, AT_SYMLINK_NOFOLLOW))
        return errno == ENOENT || POSIXFail(error, @"Cannot inspect rotation entry.");
    if (st.st_mode & (S_ISUID | S_ISGID)) return Fail(error, @"A rotation entry has unsupported permissions.");
    return !(st.st_flags & restricted) || Fail(error, @"A rotation entry disallows renames.");
}

static BOOL FlushRotationVolume(int fd, NSError **error) {
    // Persist stopped-app writes and preference replay without reopening the tree.
    return !fsync_volume_np(fd, SYNC_VOLUME_WAIT) || POSIXFail(error, @"Cannot synchronize the environment volume.");
}

static NSArray *RotationIntent(int left, NSString *leftName, int right, NSString *rightName, NSError **error) {
    SHDWDirectoryEntry lp, rp, a, b;
    if (!RotationRenameAllowed(left, leftName, error) || !RotationRenameAllowed(right, rightName, error)) return nil;
    if (SHDWDirectoryReadParent(left, &lp) || SHDWDirectoryReadParent(right, &rp) ||
        SHDWDirectoryReadEntry(left, leftName.fileSystemRepresentation, &a) ||
        SHDWDirectoryReadEntry(right, rightName.fileSystemRepresentation, &b)) {
        POSIXFail(error, @"Cannot pin rotation entry.");
        return nil;
    }
    if (lp.device != rp.device || (a.present && a.device != lp.device) || (b.present && b.device != rp.device)) {
        FailCode(error, @"cross_volume", @"Live data and the saved environment must share a filesystem.");
        return nil;
    }
    if (Same(RotationPin(a), RotationPin(b))) {
        Fail(error, @"Rotation entries have indistinguishable identities.");
        return nil;
    }
    return @[RotationPin(lp), RotationPin(rp), RotationPin(a), RotationPin(b)];
}

static BOOL ApplyRotationIntent(id intent, int left, NSString *leftName, int right, NSString *rightName, NSError **error) {
    SHDWDirectoryEntry lp, rp, a, b;
    if (![intent isKindOfClass:NSArray.class] || [intent count] != 4 ||
        !ReadRotationPin(intent[0], &lp) || !ReadRotationPin(intent[1], &rp) ||
        !ReadRotationPin(intent[2], &a) || !ReadRotationPin(intent[3], &b) ||
        lp.type != S_IFDIR || rp.type != S_IFDIR) return Fail(error, @"Rotation entry intent is invalid.");
    return SHDWDirectoryExchange(left, leftName.fileSystemRepresentation, right, rightName.fileSystemRepresentation,
                                 lp, rp, a, b) == 0 || POSIXFail(error, @"Cannot exchange environment data.");
}

static int RotationOpen(int parent, NSString *name) {
    return openat(parent, name.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
}

static int OpenRotationMainContainer(NSDictionary *context, struct stat *st, NSError **error) {
    NSString *path = context[@"roots"][@"containers/data"];
    NSDictionary *pin = context[@"pins"][@"containers/data"];
    int fd = RotationOpen(AT_FDCWD, path);
    if (fd < 0 || fstat(fd, st)) {
        POSIXFail(error, @"Cannot read the main container directory.");
    } else if ((uint64_t)st->st_dev == [pin[@"device"] unsignedLongLongValue] &&
               (uint64_t)st->st_ino == [pin[@"inode"] unsignedLongLongValue]) {
        return fd;
    } else {
        Fail(error, @"The main container directory changed.");
    }
    if (fd >= 0) close(fd);
    return -1;
}

static BOOL RestoreRotationMainContainerMtime(NSDictionary *context, id savedMtime, NSError **error) {
    if (![savedMtime isKindOfClass:NSArray.class] || [savedMtime count] != 2 ||
        ![savedMtime[0] isKindOfClass:NSNumber.class] || ![savedMtime[1] isKindOfClass:NSNumber.class])
        return Fail(error, @"The saved main container modification time is invalid.");
    struct timespec mtime = {.tv_sec = [savedMtime[0] longLongValue], .tv_nsec = [savedMtime[1] longValue]};
    if (mtime.tv_nsec < 0 || mtime.tv_nsec >= 1000000000)
        return Fail(error, @"The saved main container modification time is invalid.");

    struct stat st;
    int fd = OpenRotationMainContainer(context, &st, error);
    if (fd < 0) return NO;
    @try {
        // APFS can lower the birth time when setting an earlier mtime.
        struct timespec birth = st.st_birthtimespec;
        if (mtime.tv_sec < birth.tv_sec ||
            (mtime.tv_sec == birth.tv_sec && mtime.tv_nsec < birth.tv_nsec)) return YES;
        struct timespec times[2] = {{.tv_nsec = UTIME_OMIT}, mtime};
        BOOL changed = st.st_mtimespec.tv_sec != mtime.tv_sec || st.st_mtimespec.tv_nsec != mtime.tv_nsec;
        if ((changed && futimens(fd, times)) || fsync(fd))
            return POSIXFail(error, @"Cannot preserve the main container modification time.");
        return YES;
    } @finally { close(fd); }
}

static BOOL StandardContainerFolder(NSString *name) {
    return [@[@"Documents", @"Library", @"tmp"] containsObject:name];
}

static BOOL PlanRotationRoot(NSMutableArray *steps, NSString *prefix, NSString *relative,
                             int live, int saved, int stage, BOOL resetting, NSError **error) {
    NSArray *a = RotationNames(live, error), *b = a ? RotationNames(saved, error) : nil;
    if (!b) return NO;
    NSMutableSet *names = [NSMutableSet setWithArray:a]; [names addObjectsFromArray:b];
    if (!relative.length && Same(prefix, @"containers/data") && [b containsObject:@"Library"]) {
        int fd = RotationOpen(saved, @"Library");
        if (fd < 0) return POSIXFail(error, @"Cannot inspect the saved Library directory.");
        struct stat st;
        int status = fstatat(fd, "SplashBoard", &st, AT_SYMLINK_NOFOLLOW), failure = errno;
        close(fd);
        if (!status) return Fail(error, @"Backup contains system-managed Library data.");
        if (failure != ENOENT) { errno = failure; return POSIXFail(error, @"Cannot inspect the saved Library directory."); }
    }
    for (NSString *name in [names.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
        NSString *entry = [relative stringByAppendingPathComponent:name];
        if (SHDWContainerRegistration(entry) ||
            (Same(prefix, @"containers/data") && SHDWCurrentInstallData(entry))) continue;
        if (resetting && !relative.length && StandardContainerFolder(name)) {
            int l = RotationOpen(live, name), r = -1;
            @try {
                struct stat st;
                if (l < 0 || fstat(l, &st)) return POSIXFail(error, @"Cannot inspect the container folder.");
                if (!MakeDirectory(saved, name.fileSystemRepresentation, st.st_uid, st.st_gid, NO, error)) return NO;
                r = RotationOpen(saved, name);
                struct attrlist attr = {.bitmapcount = ATTR_BIT_MAP_COUNT, .commonattr = ATTR_CMN_CRTIME};
                if (r < 0 || fchmod(r, st.st_mode & 01777) ||
                    fsetattrlist(r, &attr, &st.st_birthtimespec, sizeof(st.st_birthtimespec), 0) ||
                    fsync(r) || fsync(saved)) return POSIXFail(error, @"Cannot prepare an empty backup folder.");
            } @finally { if (r >= 0) close(r); if (l >= 0) close(l); }
        }
        if (Same(prefix, @"containers/data") && !relative.length && Same(name, @"Library") && [a containsObject:name]) {
            int l = RotationOpen(live, name);
            if (l < 0) return POSIXFail(error, @"Cannot inspect the system Library directory.");
            @try {
                struct stat protected;
                int observed = fstatat(l, "SplashBoard", &protected, AT_SYMLINK_NOFOLLOW);
                if (observed && errno != ENOENT) return POSIXFail(error, @"Cannot inspect protected Library data.");
                if (!observed) {
                    int r = RotationOpen(saved, name);
                    if (r < 0 && errno == ENOENT) {
                        struct stat st;
                        if (fstat(l, &st) || !MakeDirectory(stage, "Library", st.st_uid, st.st_gid, NO, error))
                            return NO;
                        r = RotationOpen(stage, name);
                        NSArray *intent = r < 0 ? nil : RotationIntent(stage, name, saved, name, error);
                        if (!intent) { if (r >= 0) close(r); return NO; }
                        [steps addObject:@{@"root":prefix, @"scaffold":@YES, @"pins":intent}];
                    }
                    if (r < 0) return POSIXFail(error, @"Cannot open the saved Library directory.");
                    BOOL ok = PlanRotationRoot(steps, prefix, name, l, r, stage, NO, error);
                    close(r);
                    if (!ok) return NO;
                    continue;
                }
            } @finally { close(l); }
        }
        NSArray *intent = RotationIntent(live, name, saved, name, error);
        if (!intent) return NO;
        [steps addObject:@{@"root":prefix, @"parent":relative, @"name":name, @"pins":intent}];
    }
    return YES;
}

static int OpenExternalParent(NSString *path) {
    NSString *parent = path.stringByDeletingLastPathComponent;
    char *physical = realpath(parent.fileSystemRepresentation, NULL);
    if (!physical) return -1;
    BOOL canonical = Same(parent, @(physical));
    free(physical);
    if (!canonical) { errno = ESTALE; return -1; }
    return open(parent.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
}

static BOOL PlanExternalRotation(NSMutableArray *steps, NSDictionary *external, int containers, NSError **error) {
    for (NSString *prefix in [external.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSString *path = external[prefix], *leaf = path.lastPathComponent;
        int parked = RotationOpen(containers, prefix.lastPathComponent);
        if (parked < 0) return POSIXFail(error, @"Cannot inspect saved external data.");
        int live = OpenExternalParent(path);
        int liveError = errno;
        @try {
            NSArray *names = RotationNames(parked, error);
            if (!names) return NO;
            if (names.count && !Same(names, @[leaf]))
                return Fail(error, @"Backup contains unexpected entries in shared storage.");
            SHDWDirectoryEntry a = {0}, b;
            if (SHDWDirectoryReadEntry(parked, leaf.fileSystemRepresentation, &b))
                return POSIXFail(error, @"Cannot pin saved external data.");
            if (live < 0) {
                if (liveError == ENOENT && !b.present) continue;
                errno = liveError;
                return POSIXFail(error, @"The shared storage parent is unavailable.");
            }
            if (SHDWDirectoryReadEntry(live, leaf.fileSystemRepresentation, &a))
                return POSIXFail(error, @"Cannot pin live external data.");
            if (!a.present && !b.present) continue;
            NSArray *intent = RotationIntent(live, leaf, parked, leaf, error);
            if (!intent) return NO;
            [steps addObject:@{@"root":prefix, @"pins":intent}];
        } @finally { close(parked); if (live >= 0) close(live); }
    }
    return YES;
}

- (BOOL)applyRotationStep:(NSDictionary *)step context:(NSDictionary *)context dataFD:(int)dataFD stage:(int)stage error:(NSError **)error {
    if (![step isKindOfClass:NSDictionary.class] || !PlainString(step[@"root"]))
        return Fail(error, @"Rotation step is invalid.");
    NSString *prefix = step[@"root"], *parent = step[@"parent"], *name = step[@"name"];
    NSString *external = context[@"externalPaths"][prefix];
    if (external) {
        int containers = RotationOpen(dataFD, @"containers");
        int saved = containers < 0 ? -1 : RotationOpen(containers, prefix.lastPathComponent);
        if (containers >= 0) close(containers);
        int live = OpenExternalParent(external);
        @try {
            if (live < 0 || saved < 0) return POSIXFail(error, @"Cannot reopen authorized external storage.");
            NSString *leaf = external.lastPathComponent;
            return ApplyRotationIntent(step[@"pins"], live, leaf, saved, leaf, error);
        } @finally { if (live >= 0) close(live); if (saved >= 0) close(saved); }
    }
    NSString *path = context[@"roots"][prefix];
    BOOL nested = StandardContainerFolder(parent);
    NSString *entry = [parent stringByAppendingPathComponent:name ?: @""];
    BOOL protected = Same(prefix, @"containers/data") && SHDWSplashBoardData(entry);
    BOOL scaffold = Same(step[@"scaffold"], @YES) && Same(prefix, @"containers/data");
    if (!path || (!scaffold && (!RotationLeaf(name) || !(nested || Same(parent, @"")) ||
        SHDWContainerRegistration(entry) || protected))) return Fail(error, @"Rotation step is outside its container.");
    int l = open(path.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    int containers = RotationOpen(dataFD, @"containers");
    int r = containers < 0 ? -1 : RotationOpen(containers, prefix.lastPathComponent);
    if (containers >= 0) close(containers);
    @try {
        if (l < 0 || r < 0) return POSIXFail(error, @"Cannot open rotation containers.");
        if (scaffold) return ApplyRotationIntent(step[@"pins"], stage, @"Library", r, @"Library", error);
        if (nested) {
            int nextLive = RotationOpen(l, parent), nextSaved = RotationOpen(r, parent);
            close(l); close(r); l = nextLive; r = nextSaved;
            if (l < 0 || r < 0) return POSIXFail(error, @"Cannot open the Library directories.");
        }
        return ApplyRotationIntent(step[@"pins"], l, name, r, name, error);
    } @finally { if (l >= 0) close(l); if (r >= 0) close(r); }
}

- (NSArray *)planRotation:(NSDictionary *)context data:(int)data stage:(int)stage resetting:(BOOL)resetting error:(NSError **)error {
    NSMutableArray *steps = [NSMutableArray new];
    NSArray *layout = RotationNames(data, error);
    if (!layout) return nil;
    if (!Same(layout, @[@"containers"])) {
        Fail(error, @"Unexpected backup data directory layout.");
        return nil;
    }
    int containers = RotationOpen(data, @"containers");
    if (containers < 0) { POSIXFail(error, @"Cannot open saved container roots."); return nil; }

    @try {
        NSMutableSet *expected = [NSMutableSet new];
        for (NSString *prefix in [context[@"roots"] allKeys]) [expected addObject:prefix.lastPathComponent];
        for (NSString *prefix in [context[@"externalPaths"] allKeys]) [expected addObject:prefix.lastPathComponent];
        NSArray *actual = RotationNames(containers, error);
        if (!actual) return nil;
        if (![expected isEqual:[NSSet setWithArray:actual]]) {
            Fail(error, @"Backup directory roots differ from the installed application.");
            return nil;
        }
        for (NSString *prefix in [[context[@"roots"] allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
            NSString *path = context[@"roots"][prefix];
            int live = open(path.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            int parked = RotationOpen(containers, prefix.lastPathComponent);
            BOOL ok = live >= 0 && parked >= 0 && PlanRotationRoot(steps, prefix, @"", live, parked, stage, resetting, error);
            if (live >= 0) close(live);
            if (parked >= 0) close(parked);
            if (!ok) { if (error && !*error) POSIXFail(error, @"Cannot plan the container exchange."); return nil; }
        }
        if (!PlanExternalRotation(steps, context[@"externalPaths"], containers, error)) return nil;
    } @finally { close(containers); }
    return steps;
}
- (BOOL)applyRotationJournal:(NSMutableDictionary *)journal context:(NSDictionary *)context
                   directory:(SHDWStateDirectory *)directory data:(int)data stage:(int)stage error:(NSError **)error {
    NSArray *steps = journal[@"steps"];
    NSUInteger cursor = [journal[@"cursor"] unsignedIntegerValue];
    if (cursor > steps.count) { Fail(error, @"The rotation cursor is invalid."); return NO; }
    for (NSUInteger i = cursor; i < steps.count; ++i) {
        [self event:@"restore" stage:@"exchange"];
        if (![self guard:context directory:directory refresh:NO error:error] ||
            ![self applyRotationStep:steps[i] context:context dataFD:data stage:stage error:error]) return NO;
        journal[@"cursor"] = @(i + 1);
        if (!WritePlistAt(directory.fd, @"pending.plist", journal, error)) return NO;
    }
    return YES;
}

- (NSDictionary *)stageOutgoingState:(NSDictionary *)context previous:(NSDictionary *)previous
                              keys:(NSArray *)capturedKeys
                                 path:(NSString *)path fd:(int)fd error:(NSError **)error {
    NSDictionary *target = context[@"target"];
    NSDictionary *fingerprint = [self fingerprint:context error:error];
    if (!fingerprint) return nil;
    NSArray *keys = capturedKeys ?: [self.backend captureKeychainForTarget:target error:error];
    if (!keys || (!capturedKeys && ![self.backend validateKeychain:keys target:target error:error])) return nil;
    NSDictionary *preferences = [self.backend capturePreferencesForTarget:target error:error];
    if (!preferences || ![self.backend validatePreferences:preferences target:target error:error]) return nil;
    NSMutableDictionary *identity = [@{@"data":fingerprint[@"data"], @"configuration":fingerprint[@"configuration"]} mutableCopy];
    if (fingerprint[@"resetBaseline"]) identity[@"resetBaseline"] = fingerprint[@"resetBaseline"];
    NSData *i = Encode(identity, error), *k = Encode(keys, error), *p = Encode(preferences, error);
    if (!i || !k || !p || i.length > MaximumPayloadSize || k.length > MaximumPayloadSize || p.length > MaximumPayloadSize) {
        if (error && !*error) Fail(error, @"Outgoing state is too large.");
        return nil;
    }
    NSDictionary *info = [SHDWStateArchive captureRoots:@{} payloads:@{IdentityPayload:i, KeychainPayload:k, PreferencesPayload:p}
          toPath:[path stringByAppendingPathComponent:@"state.tar.zst"] progress:[self archiveProgressForPhase:@"backup"] error:error];
    if (!info) return nil;
    int state = openat(fd, "state.tar.zst", O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    BOOL synced = state >= 0 && SetOwner(state, self.ownerUID, self.ownerGID, error) && !fsync(state);
    if (state >= 0) close(state);
    if (!synced) { if (error && !*error) POSIXFail(error, @"Cannot synchronize outgoing state."); return nil; }
    NSDate *date = NSDate.date;
    NSDateFormatter *formatter = [NSDateFormatter new]; formatter.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    NSMutableDictionary *manifest = [@{@"format":StateFormat, @"bundleID":target[@"bundleID"],
        @"idfv":identity[@"data"][@"VendorIdentifier"], @"owner":@"phone", @"date":date,
        @"title":previous[@"title"] ?: [formatter stringFromDate:date], @"note":previous[@"note"] ?: @"",
        @"version":target[@"version"], @"build":target[@"build"], @"roots":context[@"mapping"],
        @"keychainGroups":target[@"keychainGroups"], @"stateArchiveInfo":info} mutableCopy];
    if ([context[@"externalPaths"] count]) manifest[@"externalPaths"] = context[@"externalPaths"];
    if (previous[@"deleteLocked"]) manifest[@"deleteLocked"] = previous[@"deleteLocked"];
    if (fingerprint[@"digest"]) manifest[@"digest"] = fingerprint[@"digest"];
    SetBackupAppleMetadata(manifest, previous, keys, self.backend);
    return manifest;
}

- (BOOL)stageRotationInventory:(NSDictionary *)context manifest:(NSDictionary *)manifest fd:(int)fd
                       progress:(SHDWStateProgress)progress error:(NSError **)error {
    NSDictionary *inventory = [SHDWStateArchive inventoryDirectoryRoots:context[@"roots"]
        externalPaths:context[@"externalPaths"] progress:progress error:error];
    if (!inventory || ![self validateArchiveOwnership:inventory error:error]) return NO;
    NSMutableDictionary *staged = [manifest mutableCopy];
    staged[@"archiveInfo"] = inventory;
    NSData *encoded = Encode(staged, error);
    // Leave room for metadata of empty wrappers created by the exchange.
    NSUInteger reserve = 4096 + 512 * [context[@"externalPaths"] count] + 256 * [context[@"roots"] count];
    if (!encoded || reserve >= MaximumPlistSize || encoded.length > MaximumPlistSize - reserve) {
        if (error && !*error) Fail(error, @"The outgoing directory manifest is too large.");
        return NO;
    }
    return WritePlistDataAt(fd, @"manifest.plist", encoded, error);
}

// Container roots and exchange parents remain in place during the exchange.
static NSSet<NSString *> *RotationFixedParents(NSDictionary *roots, NSArray *steps) {
    NSMutableSet *parents = [NSMutableSet setWithArray:roots.allKeys];
    for (NSDictionary *step in steps) {
        NSString *parent = Same(step[@"scaffold"], @YES) ? @"Library" : step[@"parent"];
        if (parent.length) [parents addObject:[step[@"root"] stringByAppendingPathComponent:parent]];
    }
    return parents;
}

static NSDictionary *UpdateRotationInventory(NSDictionary *inventory, NSMutableDictionary *updated) {
    if (!updated.count) return inventory;
    NSMutableArray *entries = [NSMutableArray new];
    for (NSDictionary *entry in inventory[@"entries"]) {
        NSString *name = entry[@"path"];
        [entries addObject:updated[name] ?: entry];
        [updated removeObjectForKey:name];
    }
    for (NSString *name in [[updated allKeys] sortedArrayUsingSelector:@selector(compare:)]) [entries addObject:updated[name]];
    NSMutableDictionary *info = [inventory mutableCopy];
    info[@"entries"] = entries;
    return info;
}

static NSDictionary *FinalizeRotationInventory(NSDictionary *inventory, NSString *path, NSArray *steps, NSError **error) {
    if (![inventory[@"sourceRoots"] count] || ![inventory[@"entries"] isKindOfClass:NSArray.class]) {
        Fail(error, @"Staged directory metadata is unavailable.");
        return nil;
    }
    NSMutableDictionary *updated = [NSMutableDictionary new];
    for (NSString *name in RotationFixedParents(inventory[@"sourceRoots"], steps)) {
        NSDictionary *entry = [SHDWStateArchive directoryEntryAtPath:[path stringByAppendingPathComponent:name] name:name error:error];
        if (!entry) return nil;
        updated[name] = entry;
    }
    return [SHDWStateArchive directoryInfoForStorage:UpdateRotationInventory(inventory, updated)];
}

static NSDictionary *RotationParkedRoots(NSString *dataPath, NSDictionary *sources) {
    NSMutableDictionary *roots = [NSMutableDictionary new];
    for (NSString *prefix in sources) roots[prefix] = [dataPath stringByAppendingPathComponent:prefix];
    return roots;
}

// Older in-flight transactions had no inventory staged before the exchange.
static NSDictionary *FinishParkedInventory(NSDictionary *inventory, NSString *path,
                                           NSDictionary *context, NSArray *steps, NSError **error) {
    if (inventory) return FinalizeRotationInventory(inventory, path, steps, error);
    NSMutableDictionary *sources = [context[@"roots"] mutableCopy];
    [sources addEntriesFromDictionary:context[@"externalPaths"]];
    NSMutableDictionary *info = [[SHDWStateArchive inventoryDirectoryRoots:RotationParkedRoots(path, sources)
                                                                   progress:nil error:error] mutableCopy];
    if (info) info[@"sourceRoots"] = sources;
    return info;
}

static NSDictionary *RotationContainerSources(NSDictionary *mapping, NSDictionary *external) {
    NSMutableDictionary *sources = [NSMutableDictionary dictionaryWithDictionary:external ?: @{}];
    for (NSString *prefix in mapping) sources[prefix] = mapping[prefix][@"nativePath"];
    return sources;
}

static BOOL RotationScopesMatch(NSDictionary *saved, NSDictionary *context) {
    NSDictionary *roots = saved[@"roots"], *current = context[@"mapping"];
    if (roots.count != current.count || !Same(saved[@"externalPaths"] ?: @{}, context[@"externalPaths"])) return NO;
    for (NSString *prefix in roots)
        if (!Same(roots[prefix][@"containerID"], current[prefix][@"containerID"])) return NO;
    return YES;
}

static NSMutableDictionary *RotationLiveLinkRoots(NSDictionary *context) {
    NSMutableDictionary *roots = [context[@"roots"] mutableCopy];
    for (NSString *prefix in context[@"externalPaths"])
        roots[prefix] = [context[@"externalPaths"][prefix] stringByDeletingLastPathComponent];
    return roots;
}

static BOOL RemoveParkedInstallData(int stage, NSArray *steps, NSError **error) {
    NSMutableSet *unused = [NSMutableSet setWithArray:SHDWInstallRootNames()];
    for (NSDictionary *step in steps) {
        // Older journals could exchange these items. Their parked copies are outgoing data.
        if (Same(step[@"root"], @"containers/data") && Same(step[@"parent"], @""))
            [unused removeObject:step[@"name"]];
    }
    if (!unused.count) return YES;
    int data = RotationOpen(stage, @"data");
    int containers = data < 0 ? -1 : RotationOpen(data, @"containers");
    int main = containers < 0 ? -1 : RotationOpen(containers, @"data");
    if (containers >= 0) close(containers);
    if (data >= 0) close(data);
    if (main < 0) return POSIXFail(error, @"Cannot open the parked main container.");
    @try {
        for (NSString *name in unused) {
            struct stat st;
            if (fstatat(main, name.fileSystemRepresentation, &st, AT_SYMLINK_NOFOLLOW)) {
                if (errno == ENOENT) continue;
                return POSIXFail(error, @"Cannot inspect parked installation data.");
            }
            if (!RemoveChild(main, name.fileSystemRepresentation, nil, error)) return NO;
        }
        return !fsync(main) || POSIXFail(error, @"Cannot synchronize the parked main container.");
    } @finally { close(main); }
}

- (NSDictionary *)rotateDirectory:(SHDWStateDirectory *)directory source:(NSString *)incoming
                          manifest:(NSDictionary *)source pending:(NSDictionary *)pending
                       saveCurrent:(BOOL)saveCurrent error:(NSError **)error {
    BOOL resuming = RotationPending(pending);
    BOOL resetRecovery = [pending[@"resetRecovery"] boolValue];
    NSString *bundle = directory.path.lastPathComponent;
    NSString *transaction = pending[@"transaction"] ?: NSUUID.UUID.UUIDString;
    NSString *stageName = [@".capture-" stringByAppendingString:transaction];
    NSString *stagePath = [directory.path stringByAppendingPathComponent:stageName];
    NSString *incomingPath = [[directory.path stringByAppendingPathComponent:@"snapshots"] stringByAppendingPathComponent:incoming];
    int stage = -1, saved = -1, data = -1;
    BOOL staged = NO, journaled = resuming;
    NSMutableDictionary *journal = [pending mutableCopy];
    @try {
        NSDictionary *context = [self target:bundle error:error];
        if (!context) return nil;
        NSDictionary *target = context[@"target"];
        NSString *current = UUIDValue([self.backend currentVendorIdentifierForTarget:target error:error]);
        NSString *outgoing = resuming ? pending[@"outgoing"] : current;
        if (!current) { if (error && !*error) Fail(error, @"Cannot read the active environment."); return nil; }
        if (!resuming && !resetRecovery && Same(current, incoming)) {
            FailCode(error, @"active_environment", @"This environment is already active.");
            return nil;
        }
        if (!Same(current, outgoing) &&
            !(Same(current, incoming) && [@[@"identity-pending", @"identity-committed"] containsObject:pending[@"phase"]])) {
            FailCode(error, @"idfv_mismatch", @"The active IDFV changed during the environment switch.");
            return nil;
        }
        if (resuming && !Same(pending[@"targetToken"], target[@"token"])) {
            Fail(error, @"Application containers changed during the environment switch.");
            return nil;
        }
        struct stat st;
        if (resuming) {
            saved = RotationOpen(directory.snapshots, incoming);
            if (saved < 0 || fstat(saved, &st) || !PrivateNode(st, YES, self.ownerUID, self.ownerGID)) {
                Fail(error, @"Cannot open the selected environment.");
                return nil;
            }
            source = ReadPlistAt(saved, @"manifest.plist", self.ownerUID, self.ownerGID, error);
            if (![source isKindOfClass:NSDictionary.class] || !Same(source[@"bundleID"], bundle) || !Same(source[@"idfv"], incoming) ||
                !Same(source[@"stateArchiveInfo"][@"sha256"], pending[@"stateArchiveSHA"])) {
                if (error && !*error) Fail(error, @"The pending environment changed.");
                return nil;
            }
        }
        BOOL legacy = !resuming && Same(source[@"archiveInfo"][@"format"], @"pax");
        if (resuming && ![self accessManifest:source error:error]) return nil;
        if (!legacy && !RotationScopesMatch(source, context)) {
            FailCode(error, @"container_scope_changed", @"The saved directory layout differs from the installed application.");
            return nil;
        }
        NSDictionary *payloads = [self payloads:source atPath:[incomingPath stringByAppendingPathComponent:@"state.tar.zst"] error:error];
        if (!payloads) return nil;
        [self event:@"restore" stage:@"stop"];
        if (![self stopAndSettleTarget:target error:error] ||
            ![self guard:context directory:directory refresh:YES error:error]) return nil;
        NSArray *mainContainerMtime = nil;
        if (!resuming) {
            int fd = OpenRotationMainContainer(context, &st, error);
            if (fd < 0) return nil;
            close(fd);
            mainContainerMtime = @[@(st.st_mtimespec.tv_sec), @(st.st_mtimespec.tv_nsec)];
        }
        [self event:@"restore" stage:@"validate-state"];
        if (!resuming && !resetRecovery && ![self.backend flushPreferencesForTarget:target error:error]) return nil;
        NSArray *outgoingKeys = nil;
        if (!resuming) {
            if (saveCurrent && [self.backend respondsToSelector:@selector(validateKeychain:againstCapturedKeychain:target:error:)]) {
                outgoingKeys = [self.backend captureKeychainForTarget:target error:error];
                if (!outgoingKeys || ![self.backend validateKeychain:payloads[@"keychain"] againstCapturedKeychain:outgoingKeys target:target error:error]) return nil;
            } else if (![self.backend validateKeychain:payloads[@"keychain"] target:target error:error]) return nil;
        }
        if (![self.backend validatePreferences:payloads[@"preferences"] target:target error:error] ||
            ![self.backend validateFingerprint:payloads[@"fingerprint"] target:target error:error] ||
            ![self prepareIndexMutation:directory error:error]) return nil;
        NSMutableDictionary *liveSources = [context[@"roots"] mutableCopy];
        [liveSources addEntriesFromDictionary:context[@"externalPaths"]];
        NSArray *incomingLinks = nil;
        if (!resuming) {
            NSDictionary *previous = nil;
            if (!resetRecovery) {
                int outgoingFD = RotationOpen(directory.snapshots, outgoing);
                if (outgoingFD >= 0) {
                    BOOL hasData = !RotationMetadataOnly(outgoingFD);
                    close(outgoingFD);
                    previous = [self previousActiveManifest:bundle idfv:outgoing directory:directory error:error];
                    if (!previous || ![self accessManifest:previous error:error]) return nil;
                    if (!saveCurrent && hasData) {
                        FailCode(error, @"backup_required", @"Save the current environment before switching."); return nil;
                    }
                } else if (errno != ENOENT) { POSIXFail(error, @"Cannot inspect outgoing environment."); return nil; }
            }
            if (legacy) {
                source = [self expandLegacyForRotation:source directory:directory context:context
                                           fingerprint:payloads[@"fingerprint"] error:error];
                if (!source) return nil;
            }
            saved = RotationOpen(directory.snapshots, incoming);
            if (saved < 0) { POSIXFail(error, @"Cannot open the selected environment."); return nil; }
            CollectAbandonedSnapshots(directory.fd);
            if (!MakeDirectory(directory.fd, stageName.fileSystemRepresentation, self.ownerUID, self.ownerGID, NO, error)) return nil;
            staged = YES;
            stage = RotationOpen(directory.fd, stageName);
            data = RotationOpen(saved, @"data");
            if (stage < 0 || data < 0) { POSIXFail(error, @"Cannot stage environment switch."); return nil; }
            NSDictionary *info = source[@"archiveInfo"];
            incomingLinks = [SHDWStateArchive directoryLinkRelocations:info
                                             sources:info[@"sourceRoots"] destinations:liveSources error:error];
            if (!incomingLinks) return nil;
            if (incomingLinks.count) {
                NSString *savedData = [incomingPath stringByAppendingPathComponent:@"data"];
                if (![SHDWStateArchive applyDirectoryLinkRelocations:incomingLinks
                        roots:RotationParkedRoots(savedData, liveSources) staging:-1 fixedParents:nil updatedEntries:nil error:error]) return nil;
            }
            NSDictionary *outState = nil;
            if (saveCurrent) {
                [self event:@"backup" stage:@"capture-state"];
                outState = [self stageOutgoingState:context previous:previous keys:outgoingKeys path:stagePath fd:stage error:error];
                if (!outState || !Same(outState[@"idfv"], outgoing)) {
                    if (error && !*error) Fail(error, @"The outgoing IDFV changed.");
                    return nil;
                }
            }
            [self event:saveCurrent ? @"backup" : @"restore" stage:@"plan-exchange"];
            NSArray *steps = [self planRotation:context data:data stage:stage resetting:NO error:error];
            if (!steps || (saveCurrent && ![self stageRotationInventory:context manifest:outState fd:stage
                progress:[self archiveProgressForPhase:@"backup"] error:error])) return nil;
            NSArray *move = RotationIntent(saved, @"data", stage, @"data", error);
            NSArray *publish = move && saveCurrent ? RotationIntent(directory.fd, stageName, directory.snapshots, outgoing, error) : @[];
            if (!move || !publish || ![self guard:context directory:directory refresh:YES error:error]) return nil;
            [self event:saveCurrent ? @"backup" : @"restore" stage:@"sync-before-exchange"];
            if (!FlushRotationVolume(directory.fd, error)) {
                if (error && !*error) POSIXFail(error, @"Cannot synchronize environment switch staging."); return nil;
            }
            journal = [@{@"format":StateFormat, @"operation":@"directory-rotation", @"bundleID":bundle,
                @"idfv":incoming, @"outgoing":outgoing, @"transaction":transaction, @"phase":@"exchanging",
                @"date":NSDate.date, @"steps":steps, @"cursor":@0, @"move":move, @"publish":publish,
                @"stateArchiveSHA":source[@"stateArchiveInfo"][@"sha256"], @"saveCurrent":@(saveCurrent),
                @"targetToken":target[@"token"], @"mainContainerMtime":mainContainerMtime} mutableCopy];
            if (resetRecovery) journal[@"resetRecovery"] = @YES;
            if (!saveCurrent && previous) journal[@"discardOutgoingMetadata"] = @YES;
            if (!WritePlistAt(directory.fd, @"pending.plist", journal, error)) {
                NSDictionary *visible = [self pending:directory error:NULL];
                journaled = RotationPending(visible) && Same(visible[@"transaction"], transaction);
                return nil;
            }
            journaled = YES;
        }

        NSDictionary *oldSources = source[@"archiveInfo"][@"sourceRoots"];
        NSString *phase = journal[@"phase"];
        if (Same(phase, @"exchanging")) {
            if (data < 0) data = RotationOpen(saved, @"data");
            if (stage < 0) stage = RotationOpen(directory.fd, stageName);
            if (data < 0 || stage < 0) { POSIXFail(error, @"Cannot reopen saved rotation data."); return nil; }
            if (!incomingLinks)
                incomingLinks = [SHDWStateArchive directoryLinkRelocations:source[@"archiveInfo"]
                                                        sources:oldSources destinations:liveSources error:error];
            if (!incomingLinks || ![self applyRotationJournal:journal context:context directory:directory data:data stage:stage error:error]) return nil;
            if (incomingLinks.count) {
                NSSet *fixed = RotationFixedParents(liveSources, journal[@"steps"]);
                if (![self guard:context directory:directory refresh:NO error:error] ||
                    ![SHDWStateArchive applyDirectoryLinkRelocations:incomingLinks roots:RotationLiveLinkRoots(context)
                                                        staging:stage fixedParents:fixed updatedEntries:nil error:error]) return nil;
            }
            journal[@"phase"] = phase = @"parking";
            if (!WritePlistAt(directory.fd, @"pending.plist", journal, error)) return nil;
        }
        if (Same(phase, @"parking")) {
            if (stage < 0) stage = RotationOpen(directory.fd, stageName);
            if (stage < 0 || !ApplyRotationIntent(journal[@"move"], saved, @"data", stage, @"data", error)) {
                if (error && !*error) POSIXFail(error, @"Cannot park outgoing environment data."); return nil;
            }
            if ([journal[@"saveCurrent"] boolValue]) {
                NSString *parkedData = [stagePath stringByAppendingPathComponent:@"data"];
                NSMutableDictionary *manifest = [ReadPlistAt(stage, @"manifest.plist", self.ownerUID, self.ownerGID, error) mutableCopy];
                if (![manifest isKindOfClass:NSMutableDictionary.class] || !Same(manifest[@"idfv"], outgoing)) {
                    if (error && !*error) Fail(error, @"The outgoing manifest changed."); return nil;
                }
                if (!RemoveParkedInstallData(stage, journal[@"steps"], error)) return nil;
                NSDictionary *inventory = FinishParkedInventory(manifest[@"archiveInfo"], parkedData, context, journal[@"steps"], error);
                if (!inventory) return nil;
                NSArray *outgoingLinks = [SHDWStateArchive directoryLinkRelocations:inventory
                                                     sources:oldSources destinations:liveSources error:error];
                if (!outgoingLinks) return nil;
                if (outgoingLinks.count) {
                    NSMutableDictionary *updates = [NSMutableDictionary new];
                    if (![SHDWStateArchive applyDirectoryLinkRelocations:outgoingLinks roots:RotationParkedRoots(parkedData, liveSources)
                                                        staging:stage fixedParents:nil updatedEntries:updates error:error]) return nil;
                    inventory = UpdateRotationInventory(inventory, updates);
                }
                if (![self validateArchiveOwnership:inventory error:error]) return nil;
                manifest[@"archiveInfo"] = inventory;
                if (!WritePlistAt(stage, @"manifest.plist", manifest, error)) return nil;
            }
            journal[@"phase"] = phase = @"publishing";
            if (!WritePlistAt(directory.fd, @"pending.plist", journal, error)) return nil;
        }
        if (Same(phase, @"publishing")) {
            if ([journal[@"saveCurrent"] boolValue] &&
                !ApplyRotationIntent(journal[@"publish"], directory.fd, stageName, directory.snapshots, outgoing, error)) return nil;
            journal[@"phase"] = phase = @"replaying";
            if (!WritePlistAt(directory.fd, @"pending.plist", journal, error)) return nil;
        }
        NSSet *ids = [NSSet setWithArray:[target[@"containers"] allKeys]];
        BOOL replayed = Same(phase, @"replaying");
        if (replayed) {
            [self event:@"restore" stage:@"keychain"];
            if (![self guard:context directory:directory refresh:YES error:error] ||
                ![self.backend restoreKeychain:payloads[@"keychain"] target:target error:error]) return nil;
            [self event:@"restore" stage:@"preferences"];
            if (![self guard:context directory:directory refresh:YES error:error] ||
                ![self.backend restorePreferences:payloads[@"preferences"] target:target error:error] ||
                ![self.backend flushPreferencesForTarget:target error:error]) return nil;
        }
        if (![self verifyRestoredPayloads:payloads context:context directory:directory identifiers:ids error:error]) return nil;
        if (replayed) {
            [self event:@"restore" stage:@"sync-before-identity"];
            if (!FlushRotationVolume(directory.fd, error)) return nil;
            journal[@"phase"] = phase = @"identity-pending";
            if (!WritePlistAt(directory.fd, @"pending.plist", journal, error)) return nil;
        }
        BOOL commitIdentity = Same(phase, @"identity-pending");
        if (commitIdentity && (resetRecovery || !Same(current, incoming))) {
            [self event:@"restore" stage:@"fingerprint"];
            if (![self guard:context directory:directory refresh:YES error:error] ||
                ![self.backend restoreFingerprint:payloads[@"fingerprint"] target:target error:error]) return nil;
        }
        if (![self verifyRestoredFingerprint:payloads[@"fingerprint"] context:context error:error]) return nil;
        if (commitIdentity) {
            journal[@"phase"] = @"identity-committed";
            if (!WritePlistAt(directory.fd, @"pending.plist", journal, error)) return nil;
        }
        if ([journal[@"saveCurrent"] boolValue]) {
            NSDictionary *manifest = [self manifest:bundle idfv:outgoing directory:directory verify:NO error:error];
            NSDictionary *outPayloads = manifest ? [self payloads:manifest directory:directory error:error] : nil;
            if (!outPayloads) return nil;
            [self recordIndexManifest:manifest fingerprint:outPayloads[@"fingerprint"] status:SHDWBackupStatusBackedUp];
        } else if ([journal[@"discardOutgoingMetadata"] boolValue]) {
            int fd = RotationOpen(directory.snapshots, outgoing);
            if (fd >= 0) {
                BOOL metadataOnly = RotationMetadataOnly(fd);
                close(fd);
                if (!metadataOnly) { Fail(error, @"The discarded environment now has backup data."); return nil; }
                NSString *tombstone = [@".delete-" stringByAppendingString:NSUUID.UUID.UUIDString];
                if (renameatx_np(directory.snapshots, outgoing.fileSystemRepresentation,
                                 directory.fd, tombstone.fileSystemRepresentation, RENAME_EXCL) ||
                    fsync(directory.snapshots) || fsync(directory.fd)) {
                    POSIXFail(error, @"Cannot remove discarded environment metadata."); return nil;
                }
            } else if (errno != ENOENT) {
                POSIXFail(error, @"Cannot inspect discarded environment metadata."); return nil;
            }
            [self removeIndexBundle:bundle idfv:outgoing];
        }
        [self recordIndexStatus:SHDWBackupStatusRestored bundle:bundle idfv:incoming];
        // Older journals did not capture the pre-exchange timestamp.
        if (journal[@"mainContainerMtime"] &&
            (![self guard:context directory:directory refresh:NO error:error] ||
             !RestoreRotationMainContainerMtime(context, journal[@"mainContainerMtime"], error))) return nil;
        if (unlinkat(directory.fd, "pending.plist", 0) || fsync(directory.fd)) {
            POSIXFail(error, @"Cannot finish the environment switch.");
            if (fstatat(directory.fd, "pending.plist", &st, AT_SYMLINK_NOFOLLOW))
                WritePlistAt(directory.fd, @"pending.plist", journal, NULL);
            return nil;
        }
        journaled = NO;
        CollectAbandonedSnapshots(directory.fd);
        directory.indexCanCommit = YES;
        return @{@"idfv":incoming, @"restored":@YES, @"locked":@YES, @"finalized":@(resuming)};
    } @catch (NSException *exception) {
        Fail(error, exception.reason ?: @"Environment switch interrupted.");
        return nil;
    } @finally {
        if (data >= 0) close(data);
        if (saved >= 0) close(saved);
        if (stage >= 0) close(stage);
        if (!journaled && staged) RemoveChild(directory.fd, stageName.fileSystemRepresentation, nil, NULL);
        if (journaled && error) {
            if (!*error) Fail(error, @"Environment switch is pending.");
            NSMutableDictionary *info = [(*error).userInfo mutableCopy];
            info[@"stateMayBePartial"] = @YES;
            *error = [NSError errorWithDomain:(*error).domain code:(*error).code userInfo:info];
        }
    }
}

- (NSDictionary *)expandLegacyForRotation:(NSDictionary *)manifest directory:(SHDWStateDirectory *)directory
                                   context:(NSDictionary *)context fingerprint:(NSDictionary *)fingerprint error:(NSError **)error {
    NSString *idfv = manifest[@"idfv"];
    NSMutableDictionary *prefixes = [NSMutableDictionary new];
    for (NSString *prefix in context[@"mapping"]) prefixes[context[@"mapping"][prefix][@"containerID"]] = prefix;
    NSMutableSet *identifiers = [NSMutableSet new];
    for (NSString *prefix in manifest[@"roots"]) {
        NSString *identifier = manifest[@"roots"][prefix][@"containerID"];
        if (!prefixes[identifier] || [identifiers containsObject:identifier]) {
            FailCode(error, @"container_scope_changed", @"A legacy backup container no longer has a unique authorized destination.");
            return nil;
        }
        [identifiers addObject:identifier];
    }
    NSString *stageName = [@".capture-" stringByAppendingString:NSUUID.UUID.UUIDString];
    NSString *stagePath = [directory.path stringByAppendingPathComponent:stageName];
    NSString *dataPath = [stagePath stringByAppendingPathComponent:@"data"];
    NSString *snapshotPath = [[directory.path stringByAppendingPathComponent:@"snapshots"] stringByAppendingPathComponent:idfv];
    if (!MakeDirectory(directory.fd, stageName.fileSystemRepresentation, self.ownerUID, self.ownerGID, NO, error)) return nil;
    int stage = RotationOpen(directory.fd, stageName);
    int source = RotationOpen(directory.snapshots, idfv), data = -1, containers = -1;
    BOOL published = NO;
    @try {
        if (stage < 0 || source < 0) { POSIXFail(error, @"Cannot open legacy conversion staging."); return nil; }
        if (!MakeDirectory(stage, "data", self.ownerUID, self.ownerGID, NO, error)) return nil;
        data = RotationOpen(stage, @"data");
        if (data < 0 || !MakeDirectory(data, "containers", self.ownerUID, self.ownerGID, NO, error)) {
            if (error && !*error) POSIXFail(error, @"Cannot create converted container storage.");
            return nil;
        }
        containers = RotationOpen(data, @"containers");
        if (containers < 0) { POSIXFail(error, @"Cannot open converted container storage."); return nil; }
        NSMutableDictionary *mapping = [context[@"mapping"] mutableCopy];
        for (NSString *prefix in manifest[@"roots"])
            mapping[prefixes[manifest[@"roots"][prefix][@"containerID"]]] = manifest[@"roots"][prefix];
        NSDictionary *sources = RotationContainerSources(mapping, context[@"externalPaths"]);
        NSMutableDictionary *parked = [NSMutableDictionary new], *extract = [NSMutableDictionary new];
        for (NSString *prefix in sources) {
            if (!MakeDirectory(containers, prefix.lastPathComponent.fileSystemRepresentation, self.ownerUID, self.ownerGID, NO, error)) return nil;
            parked[prefix] = [dataPath stringByAppendingPathComponent:prefix];
        }
        for (NSString *prefix in manifest[@"roots"]) extract[prefix] = parked[prefixes[manifest[@"roots"][prefix][@"containerID"]]];
        SHDWStateProgress progress = [self archiveProgressForPhase:@"restore"];
        NSArray *extracted = [SHDWStateArchive stageArchiveAtPath:[snapshotPath stringByAppendingPathComponent:@"data.tar.zst"]
              info:manifest[@"archiveInfo"] roots:extract linkRoots:manifest[@"archiveInfo"][@"sourceRoots"]
              progress:progress error:error];
        if (!extracted) return nil;
        NSMutableDictionary *renamed = [NSMutableDictionary new];
        for (NSString *prefix in manifest[@"roots"]) renamed[prefix] = prefixes[manifest[@"roots"][prefix][@"containerID"]];
        NSMutableDictionary *paths = [NSMutableDictionary new];
        NSMutableArray *entries = [NSMutableArray new];
        unsigned long long logicalSize = 0;
        for (NSDictionary *original in extracted) {
            NSString *old = original[@"path"];
            for (NSString *prefix in renamed) {
                if (![old hasPrefix:[prefix stringByAppendingString:@"/"]]) continue;
                NSMutableDictionary *entry = [original mutableCopy];
                entry[@"path"] = [renamed[prefix] stringByAppendingString:[old substringFromIndex:prefix.length]];
                paths[old] = entry[@"path"];
                if (entry[@"hardlink"]) {
                    entry[@"hardlink"] = paths[entry[@"hardlink"]];
                    if (!entry[@"hardlink"]) { Fail(error, @"Legacy backup hardlink is outside its containers."); return nil; }
                } else if (Same(entry[@"type"], @"file")) {
                    unsigned long long size = [entry[@"size"] unsignedLongLongValue];
                    if (size > LLONG_MAX - logicalSize) { Fail(error, @"Legacy backup is too large."); return nil; }
                    logicalSize += size;
                }
                [entry removeObjectForKey:@"sha256"];
                [entries addObject:entry];
                break;
            }
        }
        NSDictionary *inventory = @{@"format":@"directory", @"sourceRoots":sources,
            @"entries":entries, @"logicalSize":@(logicalSize), @"fileChecksums":@"none"};
        NSDictionary *info = FinalizeRotationInventory(inventory, dataPath, @[], error);
        if (!info) return nil;
        NSData *bytes = TransferRead(source, @"state.tar.zst", 64 * 1024 * 1024, self.ownerUID, self.ownerGID, error);
        if (!bytes || !Same(TransferHash(bytes), manifest[@"stateArchiveInfo"][@"sha256"]) ||
            !TransferWrite(stage, @"state.tar.zst", bytes, self.ownerUID, self.ownerGID, error)) {
            if (error && !*error) Fail(error, @"The legacy state changed during conversion."); return nil;
        }
        NSMutableDictionary *converted = [manifest mutableCopy];
        converted[@"roots"] = mapping;
        converted[@"archiveInfo"] = info;
        if ([context[@"externalPaths"] count]) converted[@"externalPaths"] = context[@"externalPaths"];
        if (!WritePlistAt(stage, @"manifest.plist", converted, error) ||
            ![self guard:context directory:directory refresh:YES error:error]) return nil;
        if (fsync(containers) || fsync(data) || fsync(stage) || fsync(directory.fd)) {
            POSIXFail(error, @"Cannot synchronize legacy conversion."); return nil;
        }
        if (renameatx_np(directory.fd, stageName.fileSystemRepresentation,
                         directory.snapshots, idfv.fileSystemRepresentation, RENAME_SWAP)) {
            POSIXFail(error, @"Cannot publish expanded legacy backup."); return nil;
        }
        published = YES;
        if (fsync(directory.snapshots) || fsync(directory.fd)) {
            POSIXFail(error, @"Cannot synchronize expanded legacy backup."); return nil;
        }
        [self recordIndexManifest:converted fingerprint:fingerprint status:nil];
        return converted;
    } @finally {
        if (containers >= 0) close(containers);
        if (data >= 0) close(data);
        if (source >= 0) close(source);
        if (stage >= 0) close(stage);
        if (!published) RemoveChild(directory.fd, stageName.fileSystemRepresentation, nil, NULL);
    }
}

// Finish parking before a reset can delete any live data, or before a restore
// can put the original environment back after an interrupted reset.
- (NSDictionary *)finishResetParking:(NSMutableDictionary *)journal context:(NSDictionary *)context
                               directory:(SHDWStateDirectory *)directory error:(NSError **)error {
    if (!Same(journal[@"targetToken"], context[@"target"][@"token"]) ||
        !Same(journal[@"externalPaths"], context[@"externalPaths"]) ||
        !Same(journal[@"roots"], context[@"mapping"])) {
        Fail(error, @"Application storage changed during backup and clean.");
        return nil;
    }
    if (![self guard:context directory:directory refresh:YES error:error] ||
        ![self prepareIndexMutation:directory error:error]) return nil;
    NSString *idfv = journal[@"idfv"];
    NSString *stageName = [@".capture-" stringByAppendingString:journal[@"transaction"]];
    if (Same(journal[@"phase"], @"reset-parking")) {
        int stage = RotationOpen(directory.fd, stageName);
        int data = stage < 0 ? -1 : RotationOpen(stage, @"data");
        @try {
            if (data < 0) { POSIXFail(error, @"Cannot reopen backup staging."); return nil; }
            if (![self applyRotationJournal:journal context:context directory:directory data:data stage:stage error:error]) return nil;
            NSString *path = [[directory.path stringByAppendingPathComponent:stageName] stringByAppendingPathComponent:@"data"];
            id partial = ReadPlistAt(stage, @"manifest.plist", self.ownerUID, self.ownerGID, error);
            if (![partial isKindOfClass:NSDictionary.class] || !Same(partial[@"idfv"], idfv) ||
                !Same(partial[@"stateArchiveInfo"][@"sha256"], journal[@"stateArchiveSHA"])) {
                if (error && !*error) Fail(error, @"The staged backup changed.");
                return nil;
            }
            NSMutableDictionary *manifest = [partial mutableCopy];
            NSDictionary *info = FinishParkedInventory(partial[@"archiveInfo"], path, context, journal[@"steps"], error);
            if (!info || ![self validateArchiveOwnership:info error:error]) return nil;
            manifest[@"archiveInfo"] = info;
            if (!WritePlistAt(stage, @"manifest.plist", manifest, error)) return nil;
            journal[@"phase"] = @"reset-publishing";
            if (!WritePlistAt(directory.fd, @"pending.plist", journal, error)) return nil;
        } @finally { if (data >= 0) close(data); if (stage >= 0) close(stage); }
    }
    if (!ApplyRotationIntent(journal[@"publish"], directory.fd, stageName, directory.snapshots, idfv, error)) return nil;
    NSDictionary *saved = [self manifest:journal[@"bundleID"] idfv:idfv directory:directory verify:NO error:error];
    if (!saved) return nil;
    NSDictionary *state = [self payloads:saved directory:directory error:error];
    NSString *digest = state ? DataPayloadHash(saved[@"archiveInfo"], error) : nil;
    if (!digest || !Same(saved[@"stateArchiveInfo"][@"sha256"], journal[@"stateArchiveSHA"])) {
        if (error && !*error) Fail(error, @"The published backup changed.");
        return nil;
    }
    NSDictionary *recovery = @{@"format":StateFormat, @"bundleID":journal[@"bundleID"], @"idfv":idfv,
        @"archiveSHA":digest, @"stateArchiveSHA":journal[@"stateArchiveSHA"],
        @"date":journal[@"date"], @"phase":@"resetting", @"resetRecovery":@YES};
    if (!WritePlistAt(directory.fd, @"pending.plist", recovery, error)) return nil;
    [self recordIndexManifest:saved fingerprint:state[@"fingerprint"] status:SHDWBackupStatusBackedUp];
    CollectAbandonedSnapshots(directory.fd);
    return saved;
}

- (NSDictionary *)parkForReset:(NSString *)idfv context:(NSDictionary *)context
                         directory:(SHDWStateDirectory *)directory error:(NSError **)error {
    NSString *bundle = directory.path.lastPathComponent;
    NSDictionary *previous = nil;
    struct stat st;
    if (!fstatat(directory.snapshots, idfv.fileSystemRepresentation, &st, AT_SYMLINK_NOFOLLOW)) {
        previous = [self previousActiveManifest:bundle idfv:idfv directory:directory error:error];
        if (!previous || ![self accessManifest:previous error:error]) return nil;
    } else if (errno != ENOENT) { POSIXFail(error, @"Cannot inspect the current environment backup."); return nil; }
    CollectAbandonedSnapshots(directory.fd);
    NSString *transaction = NSUUID.UUID.UUIDString;
    NSString *stageName = [@".capture-" stringByAppendingString:transaction];
    if (!MakeDirectory(directory.fd, stageName.fileSystemRepresentation, self.ownerUID, self.ownerGID, NO, error)) return nil;
    int stage = RotationOpen(directory.fd, stageName), data = -1, containers = -1;
    BOOL retained = NO;
    @try {
        if (stage < 0 || !MakeDirectory(stage, "data", self.ownerUID, self.ownerGID, NO, error)) return nil;
        data = RotationOpen(stage, @"data");
        if (data < 0 || !MakeDirectory(data, "containers", self.ownerUID, self.ownerGID, NO, error)) return nil;
        containers = RotationOpen(data, @"containers");
        if (containers < 0) return nil;
        NSArray *prefixes = [[context[@"roots"] allKeys] arrayByAddingObjectsFromArray:[context[@"externalPaths"] allKeys]];
        for (NSString *prefix in prefixes)
            if (!MakeDirectory(containers, prefix.lastPathComponent.fileSystemRepresentation, self.ownerUID, self.ownerGID, NO, error)) return nil;
        NSString *stagePath = [directory.path stringByAppendingPathComponent:stageName];
        NSDictionary *state = [self stageOutgoingState:context previous:previous keys:nil path:stagePath fd:stage error:error];
        if (!state || !Same(state[@"idfv"], idfv)) {
            if (error && !*error) FailCode(error, @"idfv_mismatch", @"The active IDFV changed before parking.");
            return nil;
        }
        NSArray *steps = [self planRotation:context data:data stage:stage resetting:YES error:error];
        if (!steps || ![self stageRotationInventory:context manifest:state fd:stage
            progress:[self archiveProgressForPhase:@"backup"] error:error]) return nil;
        NSArray *publish = RotationIntent(directory.fd, stageName, directory.snapshots, idfv, error);
        if (!publish || ![self guard:context directory:directory refresh:YES error:error] ||
            ![self prepareIndexMutation:directory error:error]) return nil;
        if (!FlushRotationVolume(directory.fd, error)) return nil;
        NSMutableDictionary *journal = [@{@"format":StateFormat, @"operation":@"directory-rotation",
            @"phase":@"reset-parking", @"bundleID":bundle, @"idfv":idfv, @"outgoing":idfv,
            @"transaction":transaction, @"date":state[@"date"], @"title":state[@"title"],
            @"resetRecovery":@YES, @"saveCurrent":@YES, @"cursor":@0, @"steps":steps,
            @"publish":publish, @"targetToken":context[@"target"][@"token"],
            @"roots":context[@"mapping"], @"externalPaths":context[@"externalPaths"],
            @"stateArchiveSHA":state[@"stateArchiveInfo"][@"sha256"]} mutableCopy];
        if (!WritePlistAt(directory.fd, @"pending.plist", journal, error)) {
            retained = !fstatat(directory.fd, "pending.plist", &st, AT_SYMLINK_NOFOLLOW);
            return nil;
        }
        retained = YES;
        return [self finishResetParking:journal context:context directory:directory error:error];
    } @finally {
        if (containers >= 0) close(containers);
        if (data >= 0) close(data);
        if (stage >= 0) close(stage);
        if (!retained) RemoveChild(directory.fd, stageName.fileSystemRepresentation, nil, NULL);
    }
}
