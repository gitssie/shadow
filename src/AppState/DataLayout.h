#ifndef SHDW_APP_STATE_DATA_LAYOUT_H
#define SHDW_APP_STATE_DATA_LAYOUT_H

#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>

typedef enum {
    SHDWDataInvalid,
    SHDWDataArchive,
    SHDWDataDirectory,
} SHDWDataLayout;

// Inspect physical entries without following links. Both representations in
// the same slot are ambiguous, including when one has the wrong type.
static inline SHDWDataLayout SHDWReadDataLayout(int fd, struct stat *info) {
    struct stat archive, tree;
    int archiveResult = fstatat(fd, "data.tar.zst", &archive, AT_SYMLINK_NOFOLLOW);
    if (archiveResult && errno != ENOENT) return SHDWDataInvalid;
    int treeResult = fstatat(fd, "data", &tree, AT_SYMLINK_NOFOLLOW);
    if (treeResult && errno != ENOENT) return SHDWDataInvalid;
    if (!archiveResult && treeResult && S_ISREG(archive.st_mode)) {
        if (info) *info = archive;
        return SHDWDataArchive;
    }
    if (!treeResult && archiveResult && S_ISDIR(tree.st_mode)) {
        if (info) *info = tree;
        return SHDWDataDirectory;
    }
    return SHDWDataInvalid;
}

#endif
