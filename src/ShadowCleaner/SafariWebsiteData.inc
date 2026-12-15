#import <os/log.h>

static NSString *const SafariBundleID = @"com.apple.mobilesafari";

static int OpenSafariLibrary(void) {
    @try {
        NSURL *url = [RegisteredProxy(SafariBundleID, NO) valueForKey:@"dataContainerURL"];
        if (!url) return -1;
        NSDictionary *container = RegisteredContainer(url, DataRoot, SafariBundleID);
        int root = OpenCleanupContainer(container);
        int library = openat(root, "Library", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (library < 0 && errno != ENOENT) os_log_error(OS_LOG_DEFAULT, "Safari Library unavailable: %d", errno);
        close(root);
        return library;
    } @catch (NSException *exception) {
        os_log_error(OS_LOG_DEFAULT, "Safari container unavailable: %@", exception.reason);
        return -1;
    }
}

static void StopSafariIfRunning(void) {
    for (NSString *identifier in @[SafariBundleID, @"com.apple.SafariViewService"]) {
        @try {
            pid_t pid = ApplicationProcessID(identifier);
            if (pid > 1 && kill(pid, SIGKILL) && errno != ESRCH)
                os_log_error(OS_LOG_DEFAULT, "Safari stop failed for %{public}@: %d", identifier, errno);
        } @catch (NSException *exception) {
            os_log_error(OS_LOG_DEFAULT, "Safari PID unavailable: %@", exception.reason);
        }
    }
}

static NSUInteger ClearSafariWebsiteData(void) {
    int library = OpenSafariLibrary();
    if (library < 0) return 0;

    StopSafariIfRunning();
    NSUInteger removed = 0;
    const char *names[] = {"Cookies", "WebKit", "Caches", "HTTPStorages"};
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
        struct stat st;
        if (fstatat(library, names[i], &st, AT_SYMLINK_NOFOLLOW) || !S_ISDIR(st.st_mode)) continue;
        if (RemoveAt(library, names[i])) removed++;
        else os_log_error(OS_LOG_DEFAULT, "Safari cleanup failed for %{public}s", names[i]);
    }
    close(library);
    return removed;
}
