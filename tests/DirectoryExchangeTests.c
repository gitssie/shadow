#include "../src/AppState/DirectoryExchange.h"
#include "../src/AppState/DataLayout.h"

#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int failSyncFor = -1;

int SHDWTestFsync(int fd) {
    if (fd == failSyncFor) {
        failSyncFor = -1;
        errno = EIO;
        return -1;
    }
    return fsync(fd);
}

static void Write(int parent, const char *name, const char *value) {
    int fd = openat(parent, name, O_WRONLY | O_CREAT | O_EXCL, 0600);
    assert(fd >= 0);
    assert(write(fd, value, strlen(value)) == (ssize_t)strlen(value));
    assert(close(fd) == 0);
}

static void Expect(int parent, const char *name, const char *value) {
    char buffer[32] = {0};
    int fd = openat(parent, name, O_RDONLY);
    assert(fd >= 0);
    assert(read(fd, buffer, sizeof(buffer) - 1) == (ssize_t)strlen(value));
    assert(close(fd) == 0);
    assert(strcmp(buffer, value) == 0);
}

static SHDWDirectoryEntry Observe(int parent, const char *name) {
    SHDWDirectoryEntry entry;
    assert(SHDWDirectoryReadEntry(parent, name, &entry) == 0);
    return entry;
}

int main(void) {
    char path[] = "/tmp/shadow-exchange-XXXXXX";
    assert(mkdtemp(path));
    int root = open(path, O_RDONLY | O_DIRECTORY);
    assert(root >= 0);
    assert(mkdirat(root, "live", 0700) == 0);
    assert(mkdirat(root, "saved", 0700) == 0);
    int live = openat(root, "live", O_RDONLY | O_DIRECTORY);
    int saved = openat(root, "saved", O_RDONLY | O_DIRECTORY);
    assert(live >= 0 && saved >= 0);
    SHDWDirectoryEntry liveID, savedID;
    assert(SHDWDirectoryReadParent(live, &liveID) == 0);
    assert(SHDWDirectoryReadParent(saved, &savedID) == 0);
    assert(SHDWReadDataLayout(saved, NULL) == SHDWDataInvalid);
    Write(saved, "data.tar.zst", "legacy");
    assert(SHDWReadDataLayout(saved, NULL) == SHDWDataArchive);
    assert(mkdirat(saved, "data", 0700) == 0);
    assert(SHDWReadDataLayout(saved, NULL) == SHDWDataInvalid);
    assert(unlinkat(saved, "data.tar.zst", 0) == 0);
    assert(SHDWReadDataLayout(saved, NULL) == SHDWDataDirectory);
    assert(unlinkat(saved, "data", AT_REMOVEDIR) == 0);
    assert(symlinkat("Documents", saved, "data") == 0);
    assert(SHDWReadDataLayout(saved, NULL) == SHDWDataInvalid);
    assert(unlinkat(saved, "data", 0) == 0);
    assert(mkdirat(live, "Documents", 0700) == 0);
    assert(mkdirat(saved, "Documents", 0700) == 0);
    Write(live, "Documents/value", "A");
    Write(saved, "Documents/value", "B");

    SHDWDirectoryEntry old = Observe(live, "Documents"), incoming = Observe(saved, "Documents");
    // Simulate exit after the kernel rename but before the journal was updated.
    assert(renameatx_np(live, "Documents", saved, "Documents", RENAME_SWAP) == 0);
    assert(SHDWDirectoryExchange(live, "Documents", saved, "Documents", liveID, savedID, old, incoming) == 0);
    Expect(live, "Documents/value", "B");
    Expect(saved, "Documents/value", "A");
    assert(SHDWDirectoryExchange(live, "Documents", saved, "Documents", liveID, savedID, old, incoming) == 0);
    Expect(live, "Documents/value", "B");
    // The rename succeeded but the second parent could not be synchronized.
    failSyncFor = saved;
    assert(SHDWDirectoryExchange(live, "Documents", saved, "Documents", liveID, savedID, incoming, old) != 0 && errno == EIO);
    Expect(live, "Documents/value", "A");
    assert(SHDWDirectoryExchange(live, "Documents", saved, "Documents", liveID, savedID, incoming, old) == 0);
    Expect(live, "Documents/value", "A");

    Write(saved, "before", "same parent");
    SHDWDirectoryEntry before = Observe(saved, "before"), after = Observe(saved, "after");
    assert(SHDWDirectoryExchange(saved, "before", saved, "after", savedID, savedID, before, after) == 0);
    assert(SHDWDirectoryExchange(saved, "before", saved, "after", savedID, savedID, before, after) == 0);
    Expect(saved, "after", "same parent");
    assert(unlinkat(saved, "after", 0) == 0);

    Write(saved, "incoming", "B only");
    SHDWDirectoryEntry absent = Observe(live, "incoming");
    SHDWDirectoryEntry file = Observe(saved, "incoming");
    assert(!absent.present);
    assert(SHDWDirectoryExchange(root, "incoming", saved, "incoming",
                                 liveID, savedID, absent, file) != 0 && errno == ESTALE);
    Expect(saved, "incoming", "B only");
    assert(SHDWDirectoryExchange(live, "incoming", saved, "incoming", liveID, savedID, absent, file) == 0);
    assert(SHDWDirectoryExchange(live, "incoming", saved, "incoming", liveID, savedID, absent, file) == 0);
    Expect(live, "incoming", "B only");
    assert(!Observe(saved, "incoming").present);
    assert(SHDWDirectoryExchange(live, "incoming", saved, "incoming", liveID, savedID, file, absent) == 0);
    Expect(saved, "incoming", "B only");

    Write(live, "incoming", "unexpected");
    assert(SHDWDirectoryExchange(live, "incoming", saved, "incoming", liveID, savedID, absent, file) != 0 && errno == ESTALE);
    Expect(live, "incoming", "unexpected");
    Expect(saved, "incoming", "B only");
    assert(SHDWDirectoryExchange(live, "../saved", saved, "incoming", liveID, savedID, absent, file) != 0 && errno == EINVAL);

    assert(symlinkat("nowhere", live, "link") == 0);
    SHDWDirectoryEntry link = Observe(live, "link");
    assert(link.type == S_IFLNK);
    assert(SHDWDirectoryExchange(live, "link", saved, "link", liveID, savedID, link, absent) == 0);
    assert(Observe(saved, "link").type == S_IFLNK);

    assert(unlinkat(live, "Documents/value", 0) == 0);
    assert(unlinkat(saved, "Documents/value", 0) == 0);
    assert(unlinkat(live, "Documents", AT_REMOVEDIR) == 0);
    assert(unlinkat(saved, "Documents", AT_REMOVEDIR) == 0);
    assert(unlinkat(live, "incoming", 0) == 0);
    assert(unlinkat(saved, "incoming", 0) == 0);
    assert(unlinkat(saved, "link", 0) == 0);
    assert(close(live) == 0 && close(saved) == 0);
    assert(unlinkat(root, "live", AT_REMOVEDIR) == 0);
    assert(unlinkat(root, "saved", AT_REMOVEDIR) == 0);
    assert(close(root) == 0 && rmdir(path) == 0);
    puts("directory exchange: nonempty directories, replay after fsync failure, absent entries, conflicts, and symlinks passed");
    return 0;
}
