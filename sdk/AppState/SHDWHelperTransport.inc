#import "SHDWHelperTransport.h"
#import "SHDWAppStateActions.h"
#include <spawn.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <stdio.h>
#include <poll.h>
#include <fcntl.h>
#include <signal.h>
#include <unistd.h>
#include <errno.h>
#include <stdlib.h>

BOOL SHDWHelperAvailable(NSString *path) {
    struct stat info;
    return path.length && !lstat(path.fileSystemRepresentation, &info) && S_ISREG(info.st_mode) &&
           info.st_uid == 0 && !(info.st_mode & 022) && (info.st_mode & S_ISUID) && info.st_nlink == 1;
}

static NSError *UnknownError(NSError *error) {
    NSMutableDictionary *info = [error.userInfo mutableCopy]; info[@"outcomeUnknown"] = @YES; info[@"errorCode"]=@"outcome_unknown";
    return [NSError errorWithDomain:error.domain code:error.code userInfo:info];
}
static pid_t StartHelper(NSString *path, NSArray<NSString *> *arguments, FILE *input, int *output) {
    int channel[2];
    if (pipe(channel)) return -1;
    char **argv = calloc(arguments.count + 2, sizeof(*argv));
    if (!argv) {
        close(channel[0]);
        close(channel[1]);
        return -1;
    }
    argv[0] = (char *)path.fileSystemRepresentation;
    for (NSUInteger i = 0; i < arguments.count; i++) argv[i + 1] = (char *)arguments[i].UTF8String;
    char *environment[] = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "HOME=/var/mobile", "LANG=C", NULL};
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attributes;
    int setup = fcntl(channel[0], F_SETFD, FD_CLOEXEC);
    if (!setup) setup = fcntl(channel[1], F_SETFD, FD_CLOEXEC);
    if (!setup) setup = posix_spawn_file_actions_init(&actions);
    BOOL actionsReady = setup == 0, attributesReady = NO;
    if (!setup) setup = posix_spawn_file_actions_adddup2(&actions, channel[1], STDOUT_FILENO);
    if (!setup) setup = posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    if (!setup) setup = input ? posix_spawn_file_actions_adddup2(&actions, fileno(input), STDIN_FILENO) : posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    if (!setup) setup = posix_spawn_file_actions_addclose(&actions, channel[0]);
    if (!setup) setup = posix_spawn_file_actions_addclose(&actions, channel[1]);
    if (!setup) { setup = posix_spawnattr_init(&attributes); attributesReady = setup == 0; }
    if (!setup) setup = posix_spawnattr_setpgroup(&attributes, 0);
    if (!setup) setup = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETPGROUP);
    pid_t child = -1;
    int spawned = setup ?: posix_spawn(&child, path.fileSystemRepresentation, &actions, &attributes, argv, environment);
    free(argv);
    if (attributesReady) posix_spawnattr_destroy(&attributes);
    if (actionsReady) posix_spawn_file_actions_destroy(&actions);
    close(channel[1]);
    if (spawned) { close(channel[0]); return -1; }
    *output = channel[0];
    return child;
}

static BOOL ReadFrames(NSMutableData *buffer, NSUInteger *scanned, NSDictionary **terminal,
                       SHDWHelperOptions options, void (^progress)(NSDictionary *)) {
    while (*scanned < buffer.length) {
        const unsigned char *raw = buffer.bytes;
        const unsigned char *newline = memchr(raw + *scanned, '\n', buffer.length - *scanned);
        if (!newline) {
            *scanned = buffer.length;
            return buffer.length <= options.frameLimit;
        }
        NSUInteger length = (NSUInteger)(newline - raw);
        if (!length || length > options.frameLimit || *terminal) return NO;
        NSData *line = [buffer subdataWithRange:NSMakeRange(0, length)];
        [buffer replaceBytesInRange:NSMakeRange(0, length + 1) withBytes:NULL length:0];
        *scanned = 0;
        NSDictionary *frame = [NSJSONSerialization JSONObjectWithData:line options:0 error:NULL];
        if (![frame isKindOfClass:NSDictionary.class]) return NO;
        if ([frame[@"event"] isEqual:@"progress"]) {
            NSDictionary *event = frame[@"progress"];
            if (!options.acceptsProgress || ![event isKindOfClass:NSDictionary.class] || event.count > 16) return NO;
            if (progress) progress(event);
        } else {
            if (!SHDWStateBoolean(frame[@"ok"])) return NO;
            *terminal = frame;
        }
    }
    return YES;
}

static NSDictionary *ReadHelper(pid_t child, int fd, SHDWHelperOptions options,
                                void (^progress)(NSDictionary *), int *status) {
    BOOL exited = NO, ended = NO;
    @try {
        int flags = fcntl(fd, F_GETFL);
        if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK)) return nil;
        NSDictionary *terminal = nil;
        NSMutableData *buffer = [NSMutableData new];
        NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + options.timeout;
        NSUInteger scanned = 0;
        while (!ended || !exited) {
            @autoreleasepool {
                if (NSProcessInfo.processInfo.systemUptime >= deadline) return nil;
                struct pollfd item = {ended ? -1 : fd, POLLIN | POLLHUP, 0};
                int ready = poll(&item, 1, ended ? 5 : 50);
                if (ready < 0 && errno != EINTR) return nil;
                if (ready > 0) {
                    if (item.revents & (POLLERR | POLLNVAL)) return nil;
                    char bytes[8192];
                    ssize_t count = read(fd, bytes, sizeof(bytes));
                    if (count > 0) {
                        [buffer appendBytes:bytes length:(NSUInteger)count];
                        if (!ReadFrames(buffer, &scanned, &terminal, options, progress)) return nil;
                    } else if (!count) {
                        ended = YES;
                    } else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) return nil;
                }
                if (!exited) {
                    pid_t result = waitpid(child, status, WNOHANG);
                    if (result == child) exited = YES;
                    else if (result < 0 && errno != EINTR) return nil;
                }
            }
        }
        // Cleanup also accepts a single JSON document without a trailing newline.
        if (!options.acceptsProgress && !terminal && buffer.length) {
            [buffer appendBytes:"\n" length:1];
            if (!ReadFrames(buffer, &scanned, &terminal, options, progress)) return nil;
        }
        return buffer.length ? nil : terminal;
    } @finally {
        close(fd);
        if (!exited || !ended) kill(-child, SIGKILL);
        if (!exited) {
            kill(child, SIGKILL);
            while (waitpid(child, status, 0) < 0 && errno == EINTR) {}
        }
    }
}

static NSError *HelperFailure(SHDWHelperFailure code, NSDictionary *reply, BOOL partial, BOOL uncertain) {
    NSMutableDictionary *info = [NSMutableDictionary new];
    info[@"stateMayBePartial"] = @(partial || [reply[@"partial"] isEqual:@YES] || [reply[@"stateMayBePartial"] isEqual:@YES]);
    info[@"partial"] = info[@"stateMayBePartial"];
    info[@"errorCode"] = @"operation_failed";
    if ([reply[@"error"] isKindOfClass:NSString.class]) info[NSLocalizedDescriptionKey] = reply[@"error"];
    if ([reply[@"details"] isKindOfClass:NSDictionary.class]) info[@"helperDetails"] = reply[@"details"];
    if ([reply[@"remainingSteps"] isKindOfClass:NSArray.class]) info[@"remainingSteps"] = reply[@"remainingSteps"];
    for (NSString *key in @[@"errorCode", @"sourceDomain", @"backupIDFV", @"step"])
        if ([reply[key] isKindOfClass:NSString.class]) info[key] = reply[key];
    for (NSString *key in @[@"sourceCode", @"posixCode"])
        if ([reply[key] isKindOfClass:NSNumber.class]) info[key] = reply[key];
    if (info[@"sourceDomain"] && info[@"sourceCode"]) {
        NSMutableDictionary *source = [NSMutableDictionary new];
        source[NSLocalizedDescriptionKey] = info[NSLocalizedDescriptionKey];
        if (info[@"posixCode"]) source[NSUnderlyingErrorKey] = [NSError errorWithDomain:NSPOSIXErrorDomain code:[info[@"posixCode"] integerValue] userInfo:nil];
        info[NSUnderlyingErrorKey] = [NSError errorWithDomain:info[@"sourceDomain"] code:[info[@"sourceCode"] integerValue] userInfo:source];
    }
    NSError *failure = [NSError errorWithDomain:@"me.jjolano.shadow.helper" code:code userInfo:info];
    BOOL unknown = uncertain || [reply[@"outcomeUnknown"] isEqual:@YES] || [info[@"errorCode"] isEqual:@"outcome_unknown"];
    return unknown ? UnknownError(failure) : failure;
}

NSDictionary *SHDWRunHelper(NSString *path, NSArray<NSString *> *arguments, NSData *inputData,
                            SHDWHelperOptions options, void (^progress)(NSDictionary *), NSError **error) {
    if (error) *error = nil;
    FILE *input = NULL;
    if (inputData) {
        input = tmpfile();
        if (!input || fchmod(fileno(input), 0600) || fcntl(fileno(input), F_SETFD, FD_CLOEXEC) ||
            fwrite(inputData.bytes, 1, inputData.length, input) != inputData.length ||
            fflush(input) || fseek(input, 0, SEEK_SET)) {
            if (input) fclose(input);
            if (error) *error = HelperFailure(SHDWHelperStartFailed, nil, NO, NO);
            return nil;
        }
    }
    int fd = -1;
    pid_t child = StartHelper(path, arguments, input, &fd);
    if (input) fclose(input);
    if (child < 0) {
        if (error) *error = HelperFailure(SHDWHelperStartFailed, nil, NO, NO);
        return nil;
    }
    int status = 0;
    NSDictionary *reply = ReadHelper(child, fd, options, progress, &status);
    if (!reply) {
        if (error) *error = HelperFailure(SHDWHelperInterrupted, nil, options.partialOnInterruption, options.mutating);
        return nil;
    }
    BOOL ok = [reply[@"ok"] boolValue];
    if (ok && WIFEXITED(status) && !WEXITSTATUS(status)) return reply;
    BOOL uncertain = ok || !WIFEXITED(status);
    if (error) *error = HelperFailure(SHDWHelperRejected, reply, uncertain && options.partialOnInterruption,
                                      uncertain && options.mutating);
    return nil;
}
