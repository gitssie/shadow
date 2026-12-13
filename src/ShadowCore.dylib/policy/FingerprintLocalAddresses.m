#import "FingerprintLocalAddresses.h"
#import "FingerprintInterfaces.h"
#include <arpa/inet.h>
#include <net/if.h>
#include <sys/sockio.h>
#include <string.h>

static BOOL shdw_local_ipv4(const struct sockaddr *address, size_t length) {
    return address && length >= sizeof(struct sockaddr_in) && address->sa_family == AF_INET &&
        address->sa_len >= sizeof(struct sockaddr_in);
}

BOOL SHDWFingerprintMapSocketAddress(NSString *bundle, const struct ifaddrs *interfaces,
    struct sockaddr *address, socklen_t length) {
    if(!shdw_local_ipv4(address, length)) return NO;
    struct sockaddr_in *local = (void *)address;
    for(const struct ifaddrs *item = interfaces; item; item = item->ifa_next) {
        if(!item->ifa_name || strcmp(item->ifa_name, "en0") ||
           !shdw_local_ipv4(item->ifa_addr, item->ifa_addr ? item->ifa_addr->sa_len : 0)) continue;
        if(((const struct sockaddr_in *)item->ifa_addr)->sin_addr.s_addr != local->sin_addr.s_addr) continue;
        uint32_t mapped;
        if(!SHDWFingerprintWiFiIPv4(bundle, &mapped)) return NO;
        local->sin_addr.s_addr = htonl(mapped);
        return YES;
    }
    return NO;
}

BOOL SHDWFingerprintMapInterfaceQuery(NSString *bundle, unsigned long request, void *argument) {
    if(!argument) return NO;
    if(request == SIOCGIFCONF) {
        struct ifconf *configuration = argument;
        if(configuration->ifc_len < 0 || !configuration->ifc_buf) return NO;
        size_t offset = 0, length = (size_t)configuration->ifc_len;
        while(length - offset >= sizeof(struct ifreq)) {
            struct ifreq *item = (void *)(configuration->ifc_buf + offset);
            size_t size = IFNAMSIZ + MAX(sizeof(struct sockaddr), (size_t)item->ifr_addr.sa_len);
            if(size > length - offset) return NO;
            SHDWFingerprintMapInterfaceQuery(bundle, SIOCGIFADDR, item);
            offset += size;
        }
        return offset == length;
    }
    if(request != SIOCGIFADDR && request != SIOCGIFNETMASK && request != SIOCGIFBRDADDR) return NO;
    struct ifreq *item = argument;
    if(strncmp(item->ifr_name, "en0", IFNAMSIZ) || !shdw_local_ipv4(&item->ifr_addr, sizeof(item->ifr_addr))) return NO;
    uint32_t mapped;
    if(!SHDWFingerprintWiFiIPv4(bundle, &mapped)) return NO;
    if(request == SIOCGIFNETMASK) mapped = 0xffffff00;
    else if(request == SIOCGIFBRDADDR) mapped = (mapped & 0xffffff00) | 255;
    ((struct sockaddr_in *)&item->ifr_addr)->sin_addr.s_addr = htonl(mapped);
    return YES;
}

NSData *SHDWFingerprintCopyRouteAddresses(NSString *bundle, const void *buffer, size_t length, unsigned wifiIndex) {
    if(!buffer && length) return nil;
    uint32_t mapped;
    if(!SHDWFingerprintWiFiIPv4(bundle, &mapped)) return nil;
    const unsigned char *bytes = buffer;
    NSMutableData *output = [NSMutableData data];
    size_t offset = 0;
    while(offset < length) {
        if(length - offset < 4) return nil;
        uint16_t size;
        memcpy(&size, bytes + offset, sizeof(size));
        if(size < 4 || size > length - offset) return nil;
        struct ifa_msghdr header = {0};
        const struct sockaddr *addresses[8] = {0};
        size_t sizes[8] = {0};
        BOOL wifi = NO;
        if(bytes[offset + 2] == 5 && bytes[offset + 3] == 0x0c) {
            if(size < sizeof(header)) return nil;
            memcpy(&header, bytes + offset, sizeof(header));
            wifi = wifiIndex && header.ifam_index == wifiIndex;
            if(wifi) {
                if(header.ifam_addrs & ~255) return nil;
                size_t cursor = sizeof(header);
                for(unsigned i = 0; i < 8; i++) {
                    if(!(header.ifam_addrs & (1 << i))) continue;
                    if(size - cursor < 2) return nil;
                    const struct sockaddr *address = (const void *)(bytes + offset + cursor);
                    size_t padded = address->sa_len ? ((size_t)address->sa_len + 3) & ~(size_t)3 : 4;
                    if(padded < 2 || padded > size - cursor) return nil;
                    addresses[i] = address; sizes[i] = padded;
                    cursor += padded;
                }
                if(cursor != size) return nil;
                wifi = addresses[5] && shdw_local_ipv4(addresses[5], sizes[5]);
            }
        }
        if(!wifi) [output appendBytes:bytes + offset length:size];
        else {
            NSUInteger start = output.length;
            [output appendBytes:&header length:sizeof(header)];
            for(unsigned i = 0; i < 8; i++) {
                if(!addresses[i]) continue;
                if(i == 2) {
                    struct sockaddr_in mask = {0};
                    mask.sin_len = sizeof(mask); mask.sin_family = AF_INET;
                    mask.sin_addr.s_addr = htonl(0xffffff00);
                    [output appendBytes:&mask length:sizeof(mask)];
                } else {
                    NSUInteger position = output.length;
                    [output appendBytes:addresses[i] length:sizes[i]];
                    if((i == 5 || i == 7) && shdw_local_ipv4(addresses[i], sizes[i])) {
                        uint32_t value = htonl(i == 5 ? mapped :
                            (mapped & 0xffffff00) | ((header.ifam_flags & IFF_BROADCAST) ? 255u : 1u));
                        memcpy((unsigned char *)output.mutableBytes + position + offsetof(struct sockaddr_in, sin_addr), &value, sizeof(value));
                    }
                }
            }
            NSUInteger messageLength = output.length - start;
            if(messageLength > UINT16_MAX) return nil;
            header.ifam_msglen = (uint16_t)messageLength;
            memcpy((unsigned char *)output.mutableBytes + start, &header, sizeof(header));
        }
        offset += size;
    }
    return output;
}
