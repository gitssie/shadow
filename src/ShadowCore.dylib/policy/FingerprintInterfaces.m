#import "FingerprintInterfaces.h"
#import "FingerprintStorage.h"
#include <CommonCrypto/CommonHMAC.h>
#include <errno.h>
#include <arpa/inet.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <pthread.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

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
        if(node->ifa_name && !strcmp(node->ifa_name, "en0")) return YES;
        struct sockaddr_in *a = (struct sockaddr_in *)address;
        uint32_t original = ntohl(a->sin_addr.s_addr);
        if(!shdw_interface_v4_unicast(original)) return YES;
        uint32_t mask = shdw_interface_v4_mask(node->ifa_netmask);
        a->sin_addr.s_addr = htonl(shdw_interface_v4(seed, original, mask));
        if(node->ifa_dstaddr && node->ifa_dstaddr->sa_family == AF_INET &&
           node->ifa_dstaddr->sa_len >= sizeof(struct sockaddr_in)) {
            struct sockaddr_in *peer = (struct sockaddr_in *)node->ifa_dstaddr;
            if(node->ifa_flags & IFF_BROADCAST)
                peer->sin_addr.s_addr = htonl((ntohl(a->sin_addr.s_addr) & mask) | ~mask);
            else if(shdw_interface_v4_unicast(ntohl(peer->sin_addr.s_addr))) {
                uint32_t peerOriginal = ntohl(peer->sin_addr.s_addr);
                uint32_t mapped = shdw_interface_v4(seed, peerOriginal, mask);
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

BOOL SHDWFingerprintCopyInterfaces(NSString *bundleID, const struct ifaddrs *source,
                                  struct ifaddrs **result) {
    if(!bundleID.length || !result) { errno = EINVAL; return NO; }
    NSData *seed = shdw_interface_seed(bundleID);
    if(seed.length != 32) { errno = ENOENT; return NO; }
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
