#import "UniversalHooks.h"
#import "../../policy/FingerprintLocalAddresses.h"
#import "../../policy/FingerprintStorage.h"
#import <Shadow/FingerprintConfiguration.h>
#import <Network/Network.h>
#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <net/if.h>
#include <sys/sysctl.h>

static BOOL shdw_local_addresses_enabled;
static int (*shdw_local_native_interfaces)(struct ifaddrs **);
static void (*shdw_local_native_free)(struct ifaddrs *);
static int (*shdw_local_original_socket)(int, struct sockaddr *, socklen_t *);

static NSString *shdw_local_address_bundle(const void *caller) {
    return shdw_local_addresses_enabled ? shdw_fingerprint_bundle_identifier_for_caller(caller) : nil;
}

static BOOL shdw_local_map_socket(NSString *bundle, struct sockaddr *address, socklen_t length) {
    if(!bundle || !shdw_local_native_interfaces || !shdw_local_native_free) return NO;
    struct ifaddrs *interfaces = NULL;
    BOOL mapped = NO;
    SHADOW_INTERNAL_SCOPE {
        if(shdw_local_native_interfaces(&interfaces) == 0)
            mapped = SHDWFingerprintMapSocketAddress(bundle, interfaces, address, length);
        if(interfaces) shdw_local_native_free(interfaces);
    }
    return mapped;
}

static int shdw_local_socket(int socket, struct sockaddr *address, socklen_t *length) {
    const void *caller = __builtin_extract_return_addr(__builtin_return_address(0));
    socklen_t capacity = length ? *length : 0;
    int result = shdw_local_original_socket(socket, address, length);
    int saved = errno;
    if(result == 0 && address && length && *length <= capacity) {
        @autoreleasepool {
            NSString *bundle = shdw_local_address_bundle(caller);
            if(bundle) shdw_local_map_socket(bundle, address, *length);
        }
    }
    errno = saved;
    return result;
}

void shdw_fingerprint_local_ioctl(unsigned long request, void *argument, const void *caller) {
    int saved = errno;
    @autoreleasepool {
        NSString *bundle = shdw_local_address_bundle(caller);
        if(bundle) {
            SHADOW_INTERNAL_SCOPE { SHDWFingerprintMapInterfaceQuery(bundle, request, argument); }
        }
    }
    errno = saved;
}

BOOL shdw_fingerprint_local_mib_query(const int *mib, u_int count, void *value, size_t *length,
    void *newp, size_t newlen, const void *caller, int *result) {
    if(!mib || count != 6 || mib[0] != CTL_NET || mib[1] != PF_ROUTE || mib[2] != 0 ||
       (mib[3] != 0 && mib[3] != AF_INET) ||
       (mib[4] != NET_RT_IFLIST && mib[4] != NET_RT_IFLIST2) || newp || newlen || !result) return NO;
    int saved = errno;
    NSString *bundle = shdw_local_address_bundle(caller);
    errno = saved;
    if(!bundle) return NO;
    size_t capacity = length ? *length : 0;
    SHADOW_INTERNAL_SCOPE {
        if(!length) { *result = sysctl((int *)mib, count, value, length, NULL, 0); saved = errno; }
        else {
            NSData *mapped = nil;
            *result = -1;
            for(unsigned attempt = 0; attempt < 3; attempt++) {
                size_t required = 0;
                if(sysctl((int *)mib, count, NULL, &required, NULL, 0) != 0) { saved = errno; break; }
                if(required > 16 * 1024 * 1024) { saved = EOVERFLOW; break; }
                NSMutableData *native = [NSMutableData dataWithLength:required];
                size_t actual = required;
                if(sysctl((int *)mib, count, native.mutableBytes, &actual, NULL, 0) != 0) {
                    saved = errno;
                    if(saved == ENOMEM) continue;
                    break;
                }
                saved = errno;
                if(actual > required) { saved = EOVERFLOW; break; }
                mapped = SHDWFingerprintCopyRouteAddresses(bundle, native.bytes, actual, if_nametoindex("en0"));
                if(!mapped) { saved = EPROTO; break; }
                *length = mapped.length;
                if(value && capacity < mapped.length) { saved = ENOMEM; break; }
                if(value && mapped.length) memcpy(value, mapped.bytes, mapped.length);
                *result = 0;
                break;
            }
        }
    }
    errno = saved;
    return YES;
}

typedef nw_endpoint_t shdw_local_copy_path_function(nw_path_t) NW_RETURNS_RETAINED;
typedef nw_endpoint_t shdw_local_create_endpoint_function(const struct sockaddr *) NW_RETURNS_RETAINED;
static shdw_local_copy_path_function *shdw_local_original_path;
static shdw_local_create_endpoint_function *shdw_local_create_endpoint;
static const struct sockaddr *(*shdw_local_endpoint_address)(nw_endpoint_t);
static nw_endpoint_t shdw_local_path(nw_path_t path) NW_RETURNS_RETAINED;
static nw_endpoint_t shdw_local_path(nw_path_t path) {
    const void *caller = __builtin_extract_return_addr(__builtin_return_address(0));
    nw_endpoint_t endpoint = shdw_local_original_path(path);
    int saved = errno;
    @autoreleasepool {
        NSString *bundle = shdw_local_address_bundle(caller);
        if(endpoint && bundle) {
            const struct sockaddr *address = shdw_local_endpoint_address(endpoint);
            if(address && address->sa_family == AF_INET && address->sa_len == sizeof(struct sockaddr_in)) {
                struct sockaddr_in copy;
                memcpy(&copy, address, sizeof(copy));
                if(shdw_local_map_socket(bundle, (struct sockaddr *)&copy, sizeof(copy))) {
                    nw_endpoint_t mapped = shdw_local_create_endpoint((const struct sockaddr *)&copy);
                    if(mapped) endpoint = mapped;
                }
            }
        }
    }
    errno = saved;
    return endpoint;
}

void *shdw_sym_policy_lookup_local_addresses(const char *name) {
    if(!shdw_local_addresses_enabled || !name) return NULL;
    if(!strcmp(name, "getsockname") && shdw_local_original_socket) return (void *)&shdw_local_socket;
    if(!strcmp(name, "nw_path_copy_effective_local_endpoint") && shdw_local_original_path) return (void *)&shdw_local_path;
    return NULL;
}

void shdw_universal_fingerprint_local_addresses(SHDWHookSession *hooks) {
    if(!hooks || !shdw_fingerprint_is_enabled()) return;
    SHADOW_INTERNAL_SCOPE {
        shdw_local_addresses_enabled = [SHDWFingerprintConfiguration usesNetworkPrivacyForConfiguration:
            SHDWFingerprintConfig(NSBundle.mainBundle.bundleIdentifier)];
        if(!shdw_local_addresses_enabled) return;
        shdw_local_native_interfaces = dlsym(RTLD_DEFAULT, "getifaddrs");
        shdw_local_native_free = dlsym(RTLD_DEFAULT, "freeifaddrs");
    }
    [hooks hookRebindSymbol:@"getsockname" withReplacement:shdw_local_socket
        outOldPtr:(void **)&shdw_local_original_socket];
    [hooks performWhenTargetAvailable:^BOOL(SHDWHookSession *session) {
        shdw_local_create_endpoint = dlsym(RTLD_DEFAULT, "nw_endpoint_create_address");
        shdw_local_endpoint_address = dlsym(RTLD_DEFAULT, "nw_endpoint_get_address");
        if(!dlsym(RTLD_DEFAULT, "nw_path_copy_effective_local_endpoint") ||
           !shdw_local_create_endpoint || !shdw_local_endpoint_address) return NO;
        [session hookRebindSymbol:@"nw_path_copy_effective_local_endpoint" withReplacement:shdw_local_path
            outOldPtr:(void **)&shdw_local_original_path];
        return YES;
    }];
}
