#include "DirectoryExchange.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static bool IsEntryName(const char *name) {
    return name && *name && strcmp(name, ".") && strcmp(name, "..") && !strchr(name, '/');
}

static SHDWDirectoryEntry EntryFromStat(struct stat info) {
    return (SHDWDirectoryEntry){
        .present = true,
        .device = info.st_dev,
        .inode = info.st_ino,
        .type = info.st_mode & S_IFMT,
        .birth = info.st_birthtimespec,
    };
}

int SHDWDirectoryReadParent(int parent, SHDWDirectoryEntry *entry) {
    if (!entry) {
        errno = EINVAL;
        return -1;
    }
    struct stat info;
    if (fstat(parent, &info)) return -1;
    if (!S_ISDIR(info.st_mode)) {
        errno = ENOTDIR;
        return -1;
    }
    *entry = EntryFromStat(info);
    return 0;
}

int SHDWDirectoryReadEntry(int parent, const char *name, SHDWDirectoryEntry *entry) {
    if (!IsEntryName(name) || !entry) {
        errno = EINVAL;
        return -1;
    }

    struct stat info;
    if (fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW)) {
        if (errno != ENOENT) return -1;
        *entry = (SHDWDirectoryEntry){0};
        return 0;
    }
    if (!S_ISREG(info.st_mode) && !S_ISDIR(info.st_mode) && !S_ISLNK(info.st_mode)) {
        errno = ENOTSUP;
        return -1;
    }
    *entry = EntryFromStat(info);
    return 0;
}

static bool SameEntry(SHDWDirectoryEntry a, SHDWDirectoryEntry b) {
    if (a.present != b.present) return false;
    if (!a.present) return true;
    return a.device == b.device && a.inode == b.inode && a.type == b.type &&
        a.birth.tv_sec == b.birth.tv_sec && a.birth.tv_nsec == b.birth.tv_nsec;
}

int SHDWDirectoryExchange(int liveParent, const char *liveName,
                          int savedParent, const char *savedName,
                          SHDWDirectoryEntry liveParentBefore, SHDWDirectoryEntry savedParentBefore,
                          SHDWDirectoryEntry liveBefore, SHDWDirectoryEntry savedBefore) {
    SHDWDirectoryEntry liveDir, savedDir;
    if (!IsEntryName(liveName) || !IsEntryName(savedName) || SameEntry(liveBefore, savedBefore)) {
        errno = EINVAL;
        return -1;
    }
    if (SHDWDirectoryReadParent(liveParent, &liveDir) ||
        SHDWDirectoryReadParent(savedParent, &savedDir)) return -1;
    if (!SameEntry(liveDir, liveParentBefore) || !SameEntry(savedDir, savedParentBefore)) {
        errno = ESTALE;
        return -1;
    }
    if (liveDir.device != savedDir.device ||
        (liveBefore.present && liveBefore.device != liveDir.device) ||
        (savedBefore.present && savedBefore.device != savedDir.device)) {
        errno = EXDEV;
        return -1;
    }
    bool sameParent = SameEntry(liveDir, savedDir);
    if (sameParent && !strcmp(liveName, savedName)) {
        errno = EINVAL;
        return -1;
    }

    SHDWDirectoryEntry live, saved;
    if (SHDWDirectoryReadEntry(liveParent, liveName, &live) ||
        SHDWDirectoryReadEntry(savedParent, savedName, &saved)) return -1;

    if (SameEntry(live, liveBefore) && SameEntry(saved, savedBefore)) {
        int result;
        if (live.present && saved.present) {
            result = renameatx_np(liveParent, liveName, savedParent, savedName, RENAME_SWAP);
        } else if (live.present) {
            result = renameatx_np(liveParent, liveName, savedParent, savedName, RENAME_EXCL);
        } else {
            result = renameatx_np(savedParent, savedName, liveParent, liveName, RENAME_EXCL);
        }
        if (result) return -1;
        if (SHDWDirectoryReadEntry(liveParent, liveName, &live) ||
            SHDWDirectoryReadEntry(savedParent, savedName, &saved)) return -1;
    }

    if (!SameEntry(live, savedBefore) || !SameEntry(saved, liveBefore)) {
        errno = ESTALE;
        return -1;
    }
    if (fsync(liveParent)) return -1;
    return sameParent ? 0 : fsync(savedParent);
}
