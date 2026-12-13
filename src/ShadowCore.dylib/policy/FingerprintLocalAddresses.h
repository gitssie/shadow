#import <Foundation/Foundation.h>
#include <ifaddrs.h>
#include <sys/socket.h>

BOOL SHDWFingerprintMapSocketAddress(NSString *bundle, const struct ifaddrs *interfaces,
    struct sockaddr *address, socklen_t length);
BOOL SHDWFingerprintMapInterfaceQuery(NSString *bundle, unsigned long request, void *argument);
NSData *SHDWFingerprintCopyRouteAddresses(NSString *bundle, const void *buffer, size_t length, unsigned wifiIndex);
