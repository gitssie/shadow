#ifndef SHDW_DIRECTORY_EXCHANGE_H
#define SHDW_DIRECTORY_EXCHANGE_H

#include <stdbool.h>
#include <sys/stat.h>

typedef struct {
    bool present;
    dev_t device;
    ino_t inode;
    mode_t type;
    struct timespec birth;
} SHDWDirectoryEntry;

// An absent entry is a valid observation. Other lookup errors are returned.
int SHDWDirectoryReadEntry(int parent, const char *name, SHDWDirectoryEntry *entry);

// Read the identity of an open parent directory for the pending operation.
int SHDWDirectoryReadParent(int parent, SHDWDirectoryEntry *entry);

// The caller holds the application lock and has durably saved the four expected
// identities. Parents must be open and pinned.
// On failure after a rename, keep the intent and retry with the same expectations.
int SHDWDirectoryExchange(int liveParent, const char *liveName,
                          int savedParent, const char *savedName,
                          SHDWDirectoryEntry liveParentBefore, SHDWDirectoryEntry savedParentBefore,
                          SHDWDirectoryEntry liveBefore, SHDWDirectoryEntry savedBefore);

#endif
