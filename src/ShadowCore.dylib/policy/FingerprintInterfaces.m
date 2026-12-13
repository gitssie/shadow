#import "FingerprintInterfaces.h"
#import "FingerprintStorage.h"
#include <CommonCrypto/CommonHMAC.h>
#include <errno.h>
#include <math.h>
#include <arpa/inet.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <pthread.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>

static NSData *shdw_interface_seed(NSString *bundleID) {
    id seed = SHDWFingerprintData(bundleID)[@"InterfaceSeed"];
    return [seed isKindOfClass:NSData.class] && [seed length] == 32 ? seed : nil;
}

static void shdw_interface_digest(NSData *seed, unsigned char family,
    const void *bytes, size_t length, unsigned char output[32]) {
    static const char label[] = "network-address-v1";
    CCHmacContext context;
    CCHmacInit(&context, kCCHmacAlgSHA256, seed.bytes, seed.length);
    CCHmacUpdate(&context, label, sizeof(label) - 1);
    CCHmacUpdate(&context, &family, sizeof(family));
    CCHmacUpdate(&context, bytes, length);
    CCHmacFinal(&context, output);
}

static void shdw_interface_encode_u64(uint64_t value, unsigned char output[8]) {
    for(unsigned i = 0; i < 8; i++) output[7 - i] = (unsigned char)(value >> (i * 8));
}

static uint32_t shdw_interface_session_delay(NSData *bootSeed, uint64_t session) {
    unsigned char input[16] = "lease-v1", digest[32];
    shdw_interface_encode_u64(session, input + 8);
    shdw_interface_digest(bootSeed, 0, input, sizeof(input), digest);
    uint32_t value = ((uint32_t)digest[0] << 24) | ((uint32_t)digest[1] << 16) |
        ((uint32_t)digest[2] << 8) | digest[3];
    return value % (12 * 60 * 60 + 1);
}

static NSUUID *shdw_interface_native_boot_uuid(void) {
    static NSUUID *uuid;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        int saved = errno;
        char value[128] = {0};
        size_t length = sizeof(value);
        if(!sysctlbyname("kern.bootsessionuuid", value, &length, NULL, 0) &&
           length && length <= sizeof(value) && value[length - 1] == '\0') {
            NSString *string = [NSString stringWithUTF8String:value];
            if(string) uuid = [[NSUUID alloc] initWithUUIDString:string];
        }
        errno = saved;
    });
    return uuid;
}

static NSData *shdw_interface_cellular_seed(NSData *seed, NSDictionary *data,
                                           NSUUID *nativeBootUUID, double uptime) {
    id offsetValue = data[@"BootTimeOffset"];
    id sessionValue = data[@"BootSessionUUID"];
    if(![offsetValue isKindOfClass:NSNumber.class] ||
       ![sessionValue isKindOfClass:NSString.class] || !nativeBootUUID) return seed;
    double offset = [offsetValue doubleValue];
    if(!isfinite(offset) || floor(offset) != offset || fabs(offset) > 86400 ||
       !isfinite(uptime) || uptime < 0 || uptime >= 1e12) return seed;
    NSUUID *bootUUID = [[NSUUID alloc] initWithUUIDString:sessionValue];
    if(!bootUUID) return seed;
    unsigned char bootInput[56] = "cellular-boot-v2", bootDigest[32];
    [bootUUID getUUIDBytes:bootInput + 16];
    [nativeBootUUID getUUIDBytes:bootInput + 32];
    shdw_interface_encode_u64((uint64_t)(int64_t)offset, bootInput + 48);
    shdw_interface_digest(seed, 0, bootInput, sizeof(bootInput), bootDigest);
    NSData *bootSeed = [NSData dataWithBytes:bootDigest length:sizeof(bootDigest)];
    double elapsed = fmax(0, uptime - offset);
    const uint64_t day = 24 * 60 * 60;
    uint64_t session = (uint64_t)(elapsed / day);
    // Adjacent daily boundaries have independent 0-12 hour delays.
    if(session && elapsed < session * day + shdw_interface_session_delay(bootSeed, session))
        session--;
    unsigned char input[16] = "addr-v1", digest[32];
    shdw_interface_encode_u64(session, input + 8);
    shdw_interface_digest(bootSeed, 0, input, sizeof(input), digest);
    return [NSData dataWithBytes:digest length:sizeof(digest)];
}

static BOOL shdw_interface_v4_unicast(uint32_t address) {
    return address && address != UINT32_MAX && (address & 0xff000000) != 0x7f000000 &&
        (address & 0xf0000000) != 0xe0000000;
}

static uint32_t shdw_interface_v4(NSData *seed, uint32_t address, uint32_t mask) {
    unsigned char digest[32];
    uint32_t input = htonl(address);
    shdw_interface_digest(seed, 4, &input, sizeof(input), digest);
    if((address & 0xffff0000) == 0xa9fe0000) {
        uint32_t mapped = 0xa9fe0000 | ((1u + digest[0] % 254u) << 8) | digest[1];
        if(mapped == address) mapped = (mapped & ~0xffu) | ((mapped + 1u) & 0xffu);
        return mapped;
    }
    uint32_t prefixMask = 0xff000000;
    if((address & 0xfff00000) == 0xac100000) prefixMask = 0xfff00000;
    else if((address & 0xffff0000) == 0xc0a80000) prefixMask = 0xffff0000;
    else if((address & 0xffc00000) == 0x64400000) prefixMask = 0xffc00000;
    uint32_t hostMask = ~mask & ~prefixMask;
    if(!hostMask) hostMask = ~prefixMask;
    uint32_t bits = ((uint32_t)digest[0] << 24) | ((uint32_t)digest[1] << 16) |
        ((uint32_t)digest[2] << 8) | digest[3];
    uint32_t host = bits & hostMask;
    if(hostMask > 1 && (host == 0 || host == hostMask)) host ^= 1;
    if(host == (address & hostMask)) {
        host = (host + 1u) & hostMask;
        if(hostMask > 1 && (host == 0 || host == hostMask)) host = 1;
        if(host == (address & hostMask)) host = hostMask > 2 ? 2 : 0;
    }
    return (address & ~hostMask) | host;
}

static uint32_t shdw_interface_wifi_v4(NSData *seed) {
    static const char label[] = "wifi-ipv4-v1";
    unsigned char digest[32];
    shdw_interface_digest(seed, 4, label, sizeof(label) - 1, digest);
    return 0xac100000u | ((uint32_t)(digest[0] & 15) << 16) |
        ((uint32_t)digest[1] << 8) | (2u + digest[2] % 253u);
}

BOOL SHDWFingerprintWiFiIPv4(NSString *bundleID, uint32_t *address) {
    NSData *seed = shdw_interface_seed(bundleID);
    if(seed.length != 32 || !address) return NO;
    *address = shdw_interface_wifi_v4(seed);
    return YES;
}

static void shdw_interface_v6(NSData *seed, struct in6_addr *address) {
    if(IN6_IS_ADDR_LOOPBACK(address) || IN6_IS_ADDR_UNSPECIFIED(address) ||
       IN6_IS_ADDR_MULTICAST(address)) return;
    struct in6_addr original = *address, input = original;
    BOOL linkLocal = IN6_IS_ADDR_LINKLOCAL(&original);
    if(linkLocal) input.s6_addr[2] = input.s6_addr[3] = 0;
    unsigned char digest[32];
    shdw_interface_digest(seed, 6, input.s6_addr, sizeof(input.s6_addr), digest);
    if(linkLocal) {
        memset(address->s6_addr, 0, 8);
        address->s6_addr[0] = 0xfe; address->s6_addr[1] = 0x80;
        address->s6_addr[2] = original.s6_addr[2];
        address->s6_addr[3] = original.s6_addr[3];
    }
    memcpy(address->s6_addr + 8, digest, 8);
    static const unsigned char zero[8] = {0};
    if(!memcmp(address->s6_addr + 8, zero, 8)) address->s6_addr[15] = 1;
    if(!memcmp(address->s6_addr + 8, original.s6_addr + 8, 8)) {
        for(int i = 15; i >= 8; i--) if(++address->s6_addr[i]) break;
        if(!memcmp(address->s6_addr + 8, zero, 8)) address->s6_addr[15] = 1;
    }
}

static struct sockaddr *shdw_interface_address_copy(const struct sockaddr *source) {
    if(!source) return NULL;
    size_t length = source->sa_len;
    if(length < 2) length = 2;
    struct sockaddr *copy = calloc(1, MAX(length, sizeof(struct sockaddr_storage)));
    if(copy) memcpy(copy, source, length);
    return copy;
}

static void shdw_interface_list_free(struct ifaddrs *head) {
    while(head) {
        struct ifaddrs *next = head->ifa_next;
        free(head->ifa_name); free(head->ifa_addr); free(head->ifa_netmask);
        free(head->ifa_dstaddr); free(head->ifa_data); free(head);
        head = next;
    }
}

static uint32_t shdw_interface_v4_mask(const struct sockaddr *netmask) {
    if(!netmask || (netmask->sa_family != AF_INET && netmask->sa_family != AF_UNSPEC))
        return 0xffffff00;
    uint32_t value = 0;
    size_t offset = offsetof(struct sockaddr_in, sin_addr);
    if(netmask->sa_len > offset) {
        size_t length = netmask->sa_len - offset;
        if(length > sizeof(value)) length = sizeof(value);
        memcpy(&value, (const unsigned char *)netmask + offset, length);
    }
    return ntohl(value);
}

static BOOL shdw_interface_transform(NSData *seed, struct ifaddrs *node) {
    struct sockaddr *address = node->ifa_addr;
    if(!address || (node->ifa_flags & IFF_LOOPBACK)) return YES;
    if(address->sa_family == AF_INET && address->sa_len >= sizeof(struct sockaddr_in)) {
        struct sockaddr_in *a = (struct sockaddr_in *)address;
        uint32_t original = ntohl(a->sin_addr.s_addr);
        if(!shdw_interface_v4_unicast(original)) return YES;
        uint32_t mask = shdw_interface_v4_mask(node->ifa_netmask);
        BOOL wifi = node->ifa_name && !strcmp(node->ifa_name, "en0");
        if(wifi) {
            struct sockaddr_in netmask = {0};
            netmask.sin_len = sizeof(netmask); netmask.sin_family = AF_INET;
            mask = 0xffffff00;
            netmask.sin_addr.s_addr = htonl(mask);
            struct sockaddr *copy = shdw_interface_address_copy((const struct sockaddr *)&netmask);
            if(!copy) return NO;
            free(node->ifa_netmask); node->ifa_netmask = copy;
            a->sin_addr.s_addr = htonl(shdw_interface_wifi_v4(seed));
        } else a->sin_addr.s_addr = htonl(shdw_interface_v4(seed, original, mask));
        if(node->ifa_dstaddr && node->ifa_dstaddr->sa_family == AF_INET &&
           node->ifa_dstaddr->sa_len >= sizeof(struct sockaddr_in)) {
            struct sockaddr_in *peer = (struct sockaddr_in *)node->ifa_dstaddr;
            if(node->ifa_flags & IFF_BROADCAST)
                peer->sin_addr.s_addr = htonl((ntohl(a->sin_addr.s_addr) & mask) | ~mask);
            else if(shdw_interface_v4_unicast(ntohl(peer->sin_addr.s_addr))) {
                uint32_t peerOriginal = ntohl(peer->sin_addr.s_addr);
                uint32_t mapped = wifi ? (ntohl(a->sin_addr.s_addr) & mask) | 1u :
                    shdw_interface_v4(seed, peerOriginal, mask);
                if(peerOriginal != original && mapped == ntohl(a->sin_addr.s_addr)) {
                    errno = EADDRINUSE;
                    return NO;
                }
                peer->sin_addr.s_addr = htonl(mapped);
            }
        }
    } else if(address->sa_family == AF_INET6 && address->sa_len >= sizeof(struct sockaddr_in6)) {
        shdw_interface_v6(seed, &((struct sockaddr_in6 *)address)->sin6_addr);
        if(node->ifa_dstaddr && node->ifa_dstaddr->sa_family == AF_INET6 &&
           node->ifa_dstaddr->sa_len >= sizeof(struct sockaddr_in6))
            shdw_interface_v6(seed, &((struct sockaddr_in6 *)node->ifa_dstaddr)->sin6_addr);
    }
    return YES;
}

typedef struct shdw_interface_owned {
    struct ifaddrs *head;
    struct shdw_interface_owned *next;
} shdw_interface_owned;
static shdw_interface_owned *shdw_interface_owned_lists;
static pthread_mutex_t shdw_interface_owned_lock = PTHREAD_MUTEX_INITIALIZER;

static BOOL shdw_interface_link_local_v4(const struct sockaddr *address) {
    if(!address || address->sa_family != AF_INET ||
       address->sa_len < offsetof(struct sockaddr_in, sin_addr) + sizeof(struct in_addr)) return NO;
    return (ntohl(((const struct sockaddr_in *)address)->sin_addr.s_addr) & 0xffff0000) == 0xa9fe0000;
}

static BOOL shdw_interface_hidden(const struct ifaddrs *source, const struct ifaddrs *item) {
    if(shdw_interface_link_local_v4(item->ifa_addr)) return YES;
    if(!item->ifa_name) return NO;
    for(const struct ifaddrs *other = source; other; other = other->ifa_next) {
        if(other->ifa_name && !strcmp(item->ifa_name, other->ifa_name) &&
           shdw_interface_link_local_v4(other->ifa_addr)) return YES;
    }
    return NO;
}

static BOOL shdw_interface_cellular_address_valid(const struct sockaddr *address, int family) {
    if(!address || address->sa_family != family) return NO;
    if(family == AF_INET)
        return address->sa_len >= sizeof(struct sockaddr_in) &&
            shdw_interface_v4_unicast(ntohl(((const struct sockaddr_in *)address)->sin_addr.s_addr));
    if(address->sa_len < sizeof(struct sockaddr_in6)) return NO;
    const struct in6_addr *ip = &((const struct sockaddr_in6 *)address)->sin6_addr;
    return !IN6_IS_ADDR_UNSPECIFIED(ip) && !IN6_IS_ADDR_LOOPBACK(ip) &&
        !IN6_IS_ADDR_MULTICAST(ip) && !IN6_IS_ADDR_LINKLOCAL(ip);
}

static BOOL shdw_interface_complete_cellular(NSData *seed, NSData *identitySeed, struct ifaddrs **head) {
    const int families[] = {AF_INET, AF_INET6};
    for(unsigned i = 0; i < sizeof(families) / sizeof(families[0]); i++) {
        int family = families[i];
        BOOL found = NO;
        struct ifaddrs *empty = NULL, **insert = NULL, **link = head;
        for(; *link; link = &(*link)->ifa_next) {
            struct ifaddrs *node = *link;
            if(!node->ifa_name || strcmp(node->ifa_name, "pdp_ip0")) continue;
            insert = &node->ifa_next;
            if(shdw_interface_cellular_address_valid(node->ifa_addr, family)) found = YES;
            else if(!empty && (!node->ifa_addr ||
                (node->ifa_addr->sa_family == family &&
                 (family != AF_INET6 || node->ifa_addr->sa_len < sizeof(struct sockaddr_in6) ||
                  !IN6_IS_ADDR_LINKLOCAL(&((const struct sockaddr_in6 *)node->ifa_addr)->sin6_addr)))))
                empty = node;
        }
        if(found) continue;
        if(!empty) {
            empty = calloc(1, sizeof(*empty));
            if(!empty) return NO;
            if(!insert) insert = link;
            empty->ifa_next = *insert;
            *insert = empty;
            empty->ifa_name = strdup("pdp_ip0");
            if(!empty->ifa_name) return NO;
        }
        struct sockaddr_storage address = {0}, netmask = {0};
        if(family == AF_INET) {
            struct sockaddr_in *a = (void *)&address, *m = (void *)&netmask;
            a->sin_len = m->sin_len = sizeof(*a);
            a->sin_family = m->sin_family = AF_INET;
            a->sin_addr.s_addr = htonl(shdw_interface_v4(seed, 0x64400001, UINT32_MAX));
            m->sin_addr.s_addr = htonl(UINT32_MAX);
        } else {
            struct sockaddr_in6 *a = (void *)&address, *m = (void *)&netmask;
            a->sin6_len = m->sin6_len = sizeof(*a);
            a->sin6_family = m->sin6_family = AF_INET6;
            unsigned char digest[32], prefixDigest[32];
            static const char label[] = "pdp_ip0-v6-v2";
            shdw_interface_digest(seed, 6, label, sizeof(label) - 1, digest);
            shdw_interface_digest(identitySeed, 6, label, sizeof(label) - 1, prefixDigest);
            memcpy(a->sin6_addr.s6_addr, digest, sizeof(a->sin6_addr.s6_addr));
            memcpy(a->sin6_addr.s6_addr, prefixDigest, 4);
            static const unsigned char allocations[] = {0x24, 0x26, 0x28, 0x2a, 0x2c};
            a->sin6_addr.s6_addr[0] = allocations[prefixDigest[16] % sizeof(allocations)];
            a->sin6_addr.s6_addr[1] &= 0x0f;
            a->sin6_addr.s6_addr[15] |= 1;
            memset(m->sin6_addr.s6_addr, 0xff, 8);
        }
        struct sockaddr *newAddress = shdw_interface_address_copy((const struct sockaddr *)&address);
        if(!newAddress) return NO;
        struct sockaddr *newMask = shdw_interface_address_copy((const struct sockaddr *)&netmask);
        if(!newMask) { free(newAddress); return NO; }
        free(empty->ifa_addr); free(empty->ifa_netmask);
        free(empty->ifa_dstaddr); free(empty->ifa_data);
        empty->ifa_addr = newAddress; empty->ifa_netmask = newMask;
        empty->ifa_dstaddr = NULL; empty->ifa_data = NULL;
        empty->ifa_flags = IFF_UP | IFF_RUNNING | IFF_POINTOPOINT | IFF_MULTICAST;
    }
    return YES;
}

BOOL SHDWFingerprintCopyInterfaces(NSString *bundleID, const struct ifaddrs *source,
                                  struct ifaddrs **result) {
    if(!bundleID.length || !result) { errno = EINVAL; return NO; }
    NSData *seed = shdw_interface_seed(bundleID);
    if(seed.length != 32) { errno = ENOENT; return NO; }
    NSData *cellularSeed = nil;
    int error = ENOMEM;
    struct ifaddrs *head = NULL, **tail = &head;
    for(const struct ifaddrs *item = source; item; item = item->ifa_next) {
        if(shdw_interface_hidden(source, item)) continue;
        struct ifaddrs *copy = calloc(1, sizeof(*copy));
        if(!copy) goto failure;
        *tail = copy; tail = &copy->ifa_next;
        copy->ifa_flags = item->ifa_flags;
        if(item->ifa_name && !(copy->ifa_name = strdup(item->ifa_name))) goto failure;
        if(item->ifa_addr && !(copy->ifa_addr = shdw_interface_address_copy(item->ifa_addr))) goto failure;
        if(item->ifa_netmask && !(copy->ifa_netmask = shdw_interface_address_copy(item->ifa_netmask))) goto failure;
        if(item->ifa_dstaddr && !(copy->ifa_dstaddr = shdw_interface_address_copy(item->ifa_dstaddr))) goto failure;
        if(item->ifa_data) {
            if(!item->ifa_addr || item->ifa_addr->sa_family != AF_LINK) {
                error = EPROTO;
                goto failure;
            }
            copy->ifa_data = malloc(sizeof(struct if_data));
            if(!copy->ifa_data) goto failure;
            memcpy(copy->ifa_data, item->ifa_data, sizeof(struct if_data));
        }
        if(!shdw_interface_transform(seed, copy)) {
            error = errno;
            goto failure;
        }
    }
    cellularSeed = shdw_interface_cellular_seed(seed, SHDWFingerprintInterfaceProfile(bundleID),
        shdw_interface_native_boot_uuid(), [NSProcessInfo processInfo].systemUptime);
    if(!shdw_interface_complete_cellular(cellularSeed, seed, &head)) {
        error = errno;
        goto failure;
    }
    if(head) {
        shdw_interface_owned *owned = malloc(sizeof(*owned));
        if(!owned) goto failure;
        owned->head = head;
        pthread_mutex_lock(&shdw_interface_owned_lock);
        owned->next = shdw_interface_owned_lists; shdw_interface_owned_lists = owned;
        pthread_mutex_unlock(&shdw_interface_owned_lock);
    }
    *result = head;
    return YES;
failure:
    shdw_interface_list_free(head);
    errno = error;
    return NO;
}

BOOL SHDWFingerprintReleaseInterfaces(struct ifaddrs *interfaces) {
    if(!interfaces) return NO;
    pthread_mutex_lock(&shdw_interface_owned_lock);
    shdw_interface_owned **link = &shdw_interface_owned_lists;
    while(*link && (*link)->head != interfaces) link = &(*link)->next;
    shdw_interface_owned *owned = *link;
    if(owned) *link = owned->next;
    pthread_mutex_unlock(&shdw_interface_owned_lock);
    if(!owned) return NO;
    shdw_interface_list_free(interfaces); free(owned);
    return YES;
}
