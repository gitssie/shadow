static BOOL CookiePath(NSString *path) {
    return [path isKindOfClass:NSString.class] &&
        [path isEqual:@"data/containers/data/Library/Cookies/Cookies.binarycookies"];
}

static int CookieParent(int slot, NSString *path, NSError **error) {
    if (!CookiePath(path)) { FailCode(error, @"invalid_request", @"Unsupported cookie storage path."); return -1; }
    int fd = dup(slot);
    for (NSString *part in path.stringByDeletingLastPathComponent.pathComponents) {
        int next = fd < 0 ? -1 : RotationOpen(fd, part);
        if (fd >= 0) close(fd);
        fd = next;
        if (fd < 0) { POSIXFail(error, @"Cannot open the saved cookie directory."); break; }
    }
    return fd;
}

static NSArray *CookieValues(NSData **contents, NSURL *url, NSArray<NSString *> *headers, NSError **error) {
    // CFNetwork accepts a pathname, so keep its work in an owner-only temporary
    // directory under the sticky system temporary directory.
    char temporary[] = "/private/var/tmp/shadow-cookie-XXXXXX";
    if (!mkdtemp(temporary)) { POSIXFail(error, @"Cannot create cookie workspace."); return nil; }
    NSString *workspace = @(temporary);
    NSString *path = [workspace stringByAppendingPathComponent:@"Cookies.binarycookies"];
    @try {
        if (*contents && ![*contents writeToFile:path options:NSDataWritingWithoutOverwriting error:error]) return nil;
        // Foundation loads CFNetwork on the supported Apple platforms.
        static void *framework;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            framework = dlopen("/System/Library/Frameworks/CFNetwork.framework/CFNetwork", RTLD_LAZY | RTLD_LOCAL);
        });
        CFTypeRef (*openStore)(CFAllocatorRef, CFURLRef, CFTypeRef) =
            framework ? dlsym(framework, "CFHTTPCookieStorageCreateFromFile") : NULL;
        if (!openStore || ![NSHTTPCookieStorage instancesRespondToSelector:@selector(_initWithCFHTTPCookieStorage:)] ||
            ![NSHTTPCookieStorage instancesRespondToSelector:@selector(_saveCookies:)]) {
            FailCode(error, @"unsupported_operation", @"Cookie file storage is unavailable on this system.");
            return nil;
        }
        CFTypeRef handle = openStore(kCFAllocatorDefault, (__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
        if (!handle) { Fail(error, @"Cannot open the staged cookie file."); return nil; }
        NSHTTPCookieStorage *store = [[NSHTTPCookieStorage alloc] _initWithCFHTTPCookieStorage:handle];
        CFRelease(handle);
        if (!store) { Fail(error, @"Cannot open the staged cookie store."); return nil; }
        // Parse the whole batch before changing the isolated file.
        NSMutableArray *parsed = [NSMutableArray new];
        for (NSString *header in headers) {
            NSArray *cookies = [NSHTTPCookie cookiesWithResponseHeaderFields:@{@"Set-Cookie":header} forURL:url];
            if (cookies.count != 1) { FailCode(error, @"invalid_request", @"Invalid Set-Cookie header."); return nil; }
            NSHTTPCookie *cookie = cookies.firstObject;
            BOOL hasDomain = NO;
            NSArray *attributes = [header componentsSeparatedByString:@";"];
            for (NSUInteger i = 1; i < attributes.count; ++i) {
                NSString *attribute = [[attributes[i] componentsSeparatedByString:@"="].firstObject
                    stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                if ([attribute caseInsensitiveCompare:@"domain"] == NSOrderedSame) hasDomain = YES;
            }
            if ((cookie.secure && ![url.scheme.lowercaseString isEqual:@"https"]) ||
                ([cookie.name hasPrefix:@"__Secure-"] && !cookie.secure) ||
                ([cookie.name hasPrefix:@"__Host-"] && (!cookie.secure || ![cookie.path isEqual:@"/"] ||
                    hasDomain))) {
                FailCode(error, @"invalid_request", @"Cookie security attributes do not match the response URL.");
                return nil;
            }
            if (cookie.sessionOnly) {
                FailCode(error, @"unsupported_operation", @"Session-only cookies cannot be persisted in an inactive WebKit store.");
                return nil;
            }
            NSString *domain = cookie.domain.lowercaseString;
            if ([domain hasPrefix:@"."]) domain = [domain substringFromIndex:1];
            NSString *host = url.host.lowercaseString;
            if (![host isEqual:domain] && ![host hasSuffix:[@"." stringByAppendingString:domain]]) {
                FailCode(error, @"invalid_request", @"Cookie domain does not match the response URL.");
                return nil;
            }
            [parsed addObject:cookie];
        }
        for (NSHTTPCookie *cookie in parsed) {
            if (cookie.expiresDate && [cookie.expiresDate timeIntervalSinceNow] <= 0) [store deleteCookie:cookie];
            else [store setCookies:@[cookie] forURL:url mainDocumentURL:url];
        }
        if (headers) {
            dispatch_semaphore_t completed = dispatch_semaphore_create(0);
            [store _saveCookies:^{ dispatch_semaphore_signal(completed); }];
            if (dispatch_semaphore_wait(completed, dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC))) {
                Fail(error, @"Cookie storage did not finish saving."); return nil;
            }
        }
        NSArray *cookies = [[store cookiesForURL:url] sortedArrayUsingComparator:^NSComparisonResult(NSHTTPCookie *a, NSHTTPCookie *b) {
            if (a.path.length != b.path.length) return a.path.length > b.path.length ? NSOrderedAscending : NSOrderedDescending;
            return [a.name compare:b.name];
        }];
        NSMutableArray *values = [NSMutableArray new];
        for (NSHTTPCookie *cookie in cookies) {
            NSMutableDictionary *item = [@{@"key":cookie.name, @"value":cookie.value, @"domain":cookie.domain,
                @"path":cookie.path, @"secure":@(cookie.secure), @"httpOnly":@(cookie.HTTPOnly),
                @"session":@(cookie.sessionOnly)} mutableCopy];
            item[@"hostOnly"] = @(![cookie.domain hasPrefix:@"."]);
            NSString *sameSite = cookie.properties[NSHTTPCookieSameSitePolicy];
            if (sameSite) item[@"sameSite"] = sameSite;
            if (cookie.expiresDate) item[@"expires"] = @([cookie.expiresDate timeIntervalSince1970]);
            [values addObject:item];
        }
        if (headers) {
            struct stat st;
            if (lstat(path.fileSystemRepresentation, &st)) {
                if (errno != ENOENT) { POSIXFail(error, @"Cannot inspect updated cookies."); return nil; }
                *contents = nil;
            } else {
                if (!S_ISREG(st.st_mode) || st.st_uid != geteuid() || st.st_nlink != 1 || st.st_size > 16 * 1024 * 1024) {
                    Fail(error, @"Invalid updated cookie file."); return nil;
                }
                NSData *updated = [NSData dataWithContentsOfFile:path options:0 error:error];
                if (!updated) return nil;
                *contents = updated;
            }
        }
        return values;
    } @finally { [NSFileManager.defaultManager removeItemAtPath:workspace error:NULL]; }
}

- (NSDictionary *)cookiesBundle:(NSString *)bundle idfv:(NSString *)idfv URL:(NSString *)address
                    setCookies:(NSArray<NSString *> *)headers error:(NSError **)error {
    if (error) *error = nil;
    NSString *canonical = UUIDValue(idfv);
    NSURL *url = [address isKindOfClass:NSString.class] && address.length <= 8192 ? [NSURL URLWithString:address] : nil;
    if (!canonical || !url.host.length || ![@[@"http", @"https"] containsObject:url.scheme.lowercaseString] ||
        url.user || url.password || (headers && (![headers isKindOfClass:NSArray.class] || headers.count > 128))) {
        FailCode(error, @"invalid_request", @"Invalid cookie request."); return nil;
    }
    NSUInteger length = 0;
    for (id header in headers) {
        if (![header isKindOfClass:NSString.class] || ![header length] || [header length] > 16384 ||
            [header rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) {
            FailCode(error, @"invalid_request", @"Invalid Set-Cookie header."); return nil;
        }
        length += [header length];
    }
    if (length > 1024 * 1024) { FailCode(error, @"invalid_request", @"Cookie batch is too large."); return nil; }
    SHDWStateDirectory *directory = nil;
    int slot = -1, parent = -1, stage = -1;
    NSString *stageName = nil;
    BOOL retained = NO;
    @try {
        directory = [self directory:bundle create:NO exclusive:YES missing:NULL error:error];
        if (!directory) return nil;
        NSDictionary *pending = [self pending:directory error:error];
        if (!pending) return nil;
        if (pending.count) { FailCode(error, @"busy", @"Finish the pending backup operation first."); return nil; }
        if (!self.currentIdentityProvider) { Fail(error, @"Current environment identity is unavailable."); return nil; }
        NSString *current = UUIDValue(self.currentIdentityProvider(bundle));
        if (!current) { Fail(error, @"Current environment identity is unavailable."); return nil; }
        if (Same(current, canonical)) { FailCode(error, @"active_environment", @"Switch away from this environment before accessing its saved cookies."); return nil; }
        NSDictionary *manifest = [self manifest:bundle idfv:canonical directory:directory verify:NO error:error];
        if (!manifest || ![self accessManifest:manifest error:error]) return nil;
        if (!Same(manifest[@"archiveInfo"][@"format"], @"directory")) {
            FailCode(error, @"unsupported_operation", @"Cookie access requires a directory backup."); return nil;
        }
        NSString *entryName = @"containers/data/Library/Cookies/Cookies.binarycookies";
        slot = RotationOpen(directory.snapshots, canonical);
        NSString *relative = [@"data/" stringByAppendingString:entryName];
        parent = slot < 0 ? -1 : CookieParent(slot, relative, error);
        if (parent < 0) return nil;
        int fd = openat(parent, "Cookies.binarycookies", O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
        struct stat original = {0};
        BOOL existed = fd >= 0;
        NSData *bytes = nil;
        @try {
            if (fd < 0 && errno == ENOENT) {
                bytes = nil;
            } else {
                if (fd < 0 || fstat(fd, &original) || !S_ISREG(original.st_mode) || original.st_nlink != 1 ||
                    original.st_uid != self.ownerUID || original.st_gid != self.ownerGID ||
                    original.st_size <= 0 || original.st_size > 16 * 1024 * 1024) {
                    Fail(error, @"The saved cookie file is unsafe or too large."); return nil;
                }
                NSMutableData *read = [NSMutableData dataWithLength:(NSUInteger)original.st_size];
                NSUInteger offset = 0;
                while (offset < read.length) {
                    ssize_t count = pread(fd, (char *)read.mutableBytes + offset, read.length - offset, offset);
                    if (count < 0 && errno == EINTR) continue;
                    if (count <= 0) { POSIXFail(error, @"Cannot read the saved cookie file."); return nil; }
                    offset += (NSUInteger)count;
                }
                bytes = read;
            }
        } @finally { if (fd >= 0) close(fd); }
        NSArray *cookies = CookieValues(&bytes, url, headers, error);
        if (!cookies) return nil;
        NSMutableArray *pairs = [NSMutableArray new];
        for (NSDictionary *cookie in cookies) [pairs addObject:[NSString stringWithFormat:@"%@=%@", cookie[@"key"], cookie[@"value"]]];
        NSDictionary *result = @{@"cookies":cookies, @"cookieString":[pairs componentsJoinedByString:@"; "]};
        if (!headers.count || (!existed && !bytes)) return result;
        NSString *transaction = NSUUID.UUID.UUIDString;
        stageName = [@".capture-" stringByAppendingString:transaction];
        if (!MakeDirectory(directory.fd, stageName.fileSystemRepresentation, self.ownerUID, self.ownerGID, NO, error)) return nil;
        stage = RotationOpen(directory.fd, stageName);
        if (stage < 0) { POSIXFail(error, @"Cannot open cookie staging."); return nil; }
        if (bytes && !TransferWrite(stage, @"Cookies.binarycookies", bytes, self.ownerUID, self.ownerGID, error)) return nil;
        fd = openat(stage, "Cookies.binarycookies", O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
        struct stat updated = {0};
        BOOL removed = fd < 0 && errno == ENOENT;
        @try {
            struct attrlist attributes = {.bitmapcount = ATTR_BIT_MAP_COUNT, .commonattr = ATTR_CMN_CRTIME};
            if (!removed && (fd < 0 || !SetOwner(fd, self.ownerUID, self.ownerGID, error) ||
                fchmod(fd, existed ? original.st_mode & 0777 : 0644) ||
                (existed && fsetattrlist(fd, &attributes, &original.st_birthtimespec, sizeof(original.st_birthtimespec), 0)) ||
                fstat(fd, &updated) || !S_ISREG(updated.st_mode) || updated.st_nlink != 1 || updated.st_size > 16 * 1024 * 1024 || fsync(fd))) {
                POSIXFail(error, @"Cannot synchronize staged cookie metadata."); return nil;
            }
        } @finally { if (fd >= 0) close(fd); }
        NSDictionary *info = [SHDWStateArchive directoryInfoForStorage:manifest[@"archiveInfo"]];
        NSArray *manifestIntent = nil;
        if (info != manifest[@"archiveInfo"]) {
            NSMutableDictionary *replacement = [manifest mutableCopy];
            replacement[@"archiveInfo"] = info;
            if (!WritePlistAt(stage, @"manifest.plist", replacement, error)) return nil;
            manifestIntent = RotationIntent(stage, @"manifest.plist", slot, @"manifest.plist", error);
            if (!manifestIntent) return nil;
        }
        NSArray *cookieIntent = RotationIntent(stage, @"Cookies.binarycookies", parent, @"Cookies.binarycookies", error);
        if (!cookieIntent || ![self prepareIndexMutation:directory error:error] || fsync(stage) || fsync(directory.fd)) return nil;
        NSMutableDictionary *journal = [@{@"operation":@"state-import", @"format":StateFormat, @"bundleID":bundle,
            @"idfv":canonical, @"transaction":transaction, @"cookiePath":relative, @"cookie":cookieIntent} mutableCopy];
        if (manifestIntent) journal[@"manifest"] = manifestIntent;
        if (!WritePlistAt(directory.fd, @"pending.plist", journal, error)) {
            struct stat st;
            retained = !fstatat(directory.fd, "pending.plist", &st, AT_SYMLINK_NOFOLLOW);
            return nil;
        }
        retained = YES;
        return [self completeStateImport:journal directory:directory error:error] ? result : nil;
    } @catch (NSException *exception) {
        Fail(error, exception.reason ?: @"Cookie operation failed."); return nil;
    } @finally {
        if (stage >= 0) close(stage);
        if (parent >= 0) close(parent);
        if (slot >= 0) close(slot);
        if (directory && stageName && !retained) RemoveChild(directory.fd, stageName.fileSystemRepresentation, nil, NULL);
        [self finishIndexDirectory:directory failure:error ? *error : nil];
    }
}

- (BOOL)applyCookieImport:(NSDictionary *)journal staging:(int)stage slot:(int)slot error:(NSError **)error {
    int parent = CookieParent(slot, journal[@"cookiePath"], error);
    if (parent < 0) return NO;
    @try {
        return ApplyRotationIntent(journal[@"cookie"], stage, @"Cookies.binarycookies", parent, @"Cookies.binarycookies", error);
    } @finally { close(parent); }
}
