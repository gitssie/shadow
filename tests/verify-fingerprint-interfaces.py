"""Run production interface policy/wrappers with native API and allocation doubles."""
from pathlib import Path
import subprocess
import sys
import tempfile

if sys.platform != "darwin":
    raise SystemExit("This optional check requires Darwin sockaddr layouts and Foundation")
root = Path(__file__).resolve().parents[1]
policy = (root / "src/ShadowCore.dylib/policy/FingerprintInterfaces.m").read_text()
policy = policy.replace('#import "FingerprintInterfaces.h"', '')
wrapper = (root / "src/ShadowCore.dylib/hooks/Universal/FingerprintInterfaces.x").read_text()
wrapper = "\n".join(line for line in wrapper.splitlines() if not line.startswith("#import"))
assert "usesNetworkPrivacyForConfiguration:" in wrapper
configuration_source=(root / "src/Shadow.framework/Fingerprint/Configuration.m").read_text()
start=configuration_source.index("+ (BOOL)usesNetworkPrivacyForConfiguration:")
end=configuration_source.index("{",start)+1
depth=1
while depth:
    depth+=(configuration_source[end]=="{")-(configuration_source[end]=="}")
    end+=1
privacy_method=configuration_source[start:end]
config_fixture = r'''
static NSDictionary *savedConfiguration;
static unsigned configurationReads;
NSDictionary *SHDWFingerprintConfig(NSString *bundle) {
    (void)bundle;assert(internalDepth);configurationReads++;return savedConfiguration;
}
@interface SHDWFingerprintConfiguration:NSObject
+ (BOOL)usesNetworkPrivacyForConfiguration:(NSDictionary *)configuration;
@end
@implementation SHDWFingerprintConfiguration
''' + privacy_method + "\n@end\n"
prefix = r'''
#import <Foundation/Foundation.h>
#include <string.h>
NSDictionary *SHDWFingerprintData(NSString *bundleID) {
    if([bundleID isEqual:@"invalid.seed"]) return @{@"InterfaceSeed":@"01234567890123456789012345678901"};
    if([bundleID isEqual:@"missing.seed"]) return @{};
    unsigned char bytes[32];
    memset(bytes, [bundleID isEqual:@"another.bundle"] ? 2 : 1, sizeof(bytes));
    return @{@"InterfaceSeed": [NSData dataWithBytes:bytes length:sizeof(bytes)]};
}

#include <CommonCrypto/CommonHMAC.h>
#include <ifaddrs.h>
#include <arpa/inet.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <dlfcn.h>
#include <errno.h>
#include <assert.h>
static _Thread_local long failAt = -1, allocationCount;
static BOOL failAllocation(void) {
    if(allocationCount++ == failAt) { errno = ENOMEM; return YES; } return NO;
}
static void *faultMalloc(size_t n) { return failAllocation() ? NULL : malloc(n); }
static void *faultCalloc(size_t n, size_t s) { return failAllocation() ? NULL : calloc(n, s); }
static char *faultStrdup(const char *s) { return failAllocation() ? NULL : strdup(s); }
#define malloc faultMalloc
#define calloc faultCalloc
#define strdup faultStrdup
'''
middle = r'''
#undef malloc
#undef calloc
#undef strdup
static struct ifaddrs *nativeFixture;
static int nativeStatus;
static unsigned nativeGets, nativeFrees;
static unsigned hookRequests;
static BOOL failGetInstall, failFreeInstall, missingSymbols;
static _Thread_local unsigned internalDepth;
static _Thread_local BOOL appCaller = YES;
static NSString *callerBundle = @"test.bundle";
static void leaveScope(BOOL *active) { (void)active; assert(internalDepth); internalDepth--; }
#define SHADOW_INTERNAL_SCOPE for(BOOL active __attribute__((cleanup(leaveScope))) = (++internalDepth, YES); active; active = NO)
#define __builtin_return_address(n) ((void *)1)
#define __builtin_extract_return_addr(c) (c)
static NSString *shdw_fingerprint_bundle_identifier_for_caller(const void *caller) {
    assert(caller); return appCaller && !internalDepth ? callerBundle : nil;
}
static struct sockaddr *plainAddress(const struct sockaddr *a) {
    if(!a) return NULL;
    size_t size = MAX((size_t)a->sa_len, sizeof(struct sockaddr_storage));
    struct sockaddr *copy = calloc(1, size); assert(copy);
    memcpy(copy, a, MAX((size_t)a->sa_len, (size_t)2)); return copy;
}
static struct ifaddrs *plainClone(const struct ifaddrs *source) {
    struct ifaddrs *head = NULL, **tail = &head;
    for(; source; source = source->ifa_next) {
        struct ifaddrs *node = calloc(1, sizeof(*node)); assert(node);
        node->ifa_flags = source->ifa_flags;
        node->ifa_name = source->ifa_name ? strdup(source->ifa_name) : NULL;
        node->ifa_addr = plainAddress(source->ifa_addr);
        node->ifa_netmask = plainAddress(source->ifa_netmask);
        node->ifa_dstaddr = plainAddress(source->ifa_dstaddr);
        if(source->ifa_data) { node->ifa_data = malloc(sizeof(struct if_data)); memcpy(node->ifa_data, source->ifa_data, sizeof(struct if_data)); }
        *tail = node; tail = &node->ifa_next;
    }
    return head;
}
static void plainFree(struct ifaddrs *head) {
    while(head) { struct ifaddrs *next = head->ifa_next;
        free(head->ifa_name); free(head->ifa_addr); free(head->ifa_netmask);
        free(head->ifa_dstaddr); free(head->ifa_data); free(head); head = next; }
}
static int nativeGet(struct ifaddrs **out) {
    __atomic_fetch_add(&nativeGets, 1, __ATOMIC_RELAXED);
    errno = EINPROGRESS;
    if(nativeStatus) return nativeStatus;
    if(out) *out = plainClone(nativeFixture); return 0;
}
static void nativeFree(struct ifaddrs *head) {
    __atomic_fetch_add(&nativeFrees, 1, __ATOMIC_RELAXED); plainFree(head); errno = EDOM;
}
static void *fakeDlsym(void *handle, const char *name) {
    (void)handle; if(missingSymbols) return NULL;
    if(!strcmp(name, "getifaddrs")) return (void *)nativeGet;
    if(!strcmp(name, "freeifaddrs")) return (void *)nativeFree;
    assert(0); return NULL;
}
#define dlsym fakeDlsym
@interface SHDWHookSession : NSObject
- (BOOL)hookRebindSymbol:(NSString *)name withReplacement:(void *)replacement outOldPtr:(void **)cell;
@end
@implementation SHDWHookSession
- (BOOL)hookRebindSymbol:(NSString *)name withReplacement:(void *)replacement outOldPtr:(void **)cell {
    hookRequests++;
    assert(replacement && cell);
    BOOL get = [name isEqual:@"getifaddrs"];
    BOOL fail = get ? failGetInstall : failFreeInstall;
    *cell = fail ? NULL : get ? (void *)nativeGet : (void *)nativeFree;
    return !fail;
}
@end
'''
suffix = r'''
static struct sockaddr *address(int family, const char *text) {
    struct sockaddr_storage *storage = calloc(1, sizeof(*storage)); assert(storage);
    if(family == AF_INET) {
        struct sockaddr_in *a = (void *)storage; a->sin_len = sizeof(*a); a->sin_family = AF_INET;
        assert(inet_pton(AF_INET, text, &a->sin_addr) == 1); a->sin_port = htons(19);
    } else {
        struct sockaddr_in6 *a = (void *)storage; a->sin6_len = sizeof(*a); a->sin6_family = AF_INET6;
        assert(inet_pton(AF_INET6, text, &a->sin6_addr) == 1); a->sin6_scope_id = 7; a->sin6_port = htons(23);
    }
    return (void *)storage;
}
static struct ifaddrs *node(const char *name, int family, const char *text) {
    struct ifaddrs *n = calloc(1, sizeof(*n)); assert(n); n->ifa_name = strdup(name);
    n->ifa_flags = IFF_UP; n->ifa_addr = address(family, text);
    n->ifa_netmask = address(family, family == AF_INET ? "255.255.255.0" : "ffff:ffff:ffff:ffff::");
    return n;
}
static void append(struct ifaddrs **head, struct ifaddrs *next) {
    while(*head) head = &(*head)->ifa_next; *head = next;
}
static struct ifaddrs *find(struct ifaddrs *head, const char *name) {
    for(; head; head = head->ifa_next) if(!strcmp(head->ifa_name, name)) return head; return NULL;
}
static NSData *serialize(const struct ifaddrs *head) {
    NSMutableData *bytes = [NSMutableData data];
    for(; head; head = head->ifa_next) {
        if(head->ifa_name) [bytes appendBytes:head->ifa_name length:strlen(head->ifa_name)+1];
        [bytes appendBytes:&head->ifa_flags length:sizeof(head->ifa_flags)];
        for(unsigned i = 0; i < 3; i++) {
            const struct sockaddr *a = i == 0 ? head->ifa_addr : i == 1 ? head->ifa_netmask : head->ifa_dstaddr;
            if(a) [bytes appendBytes:a length:a->sa_len];
        }
        if(head->ifa_data) [bytes appendBytes:head->ifa_data length:sizeof(struct if_data)];
    }
    return [bytes copy];
}
static uint32_t v4(struct ifaddrs *n) { return ntohl(((struct sockaddr_in *)n->ifa_addr)->sin_addr.s_addr); }
static void checkMapped(struct ifaddrs *copy, const struct ifaddrs *source) {
    const struct ifaddrs *s = source;
    for(struct ifaddrs *n = copy; n; n = n->ifa_next, s = s->ifa_next) {
        while(s && (!strcmp(s->ifa_name,"unusual-7") || !strcmp(s->ifa_name,"en2"))) s=s->ifa_next;
        assert(s && !strcmp(n->ifa_name, s->ifa_name));
        assert(n != s && n->ifa_name != s->ifa_name && n->ifa_flags == s->ifa_flags);
        if(n->ifa_addr) assert(n->ifa_addr != s->ifa_addr);
        if(n->ifa_netmask) assert(n->ifa_netmask != s->ifa_netmask && !memcmp(n->ifa_netmask, s->ifa_netmask, s->ifa_netmask->sa_len));
        if(n->ifa_data) assert(n->ifa_data != s->ifa_data && !memcmp(n->ifa_data, s->ifa_data, sizeof(struct if_data)));
    }
    while(s && (!strcmp(s->ifa_name,"unusual-7") || !strcmp(s->ifa_name,"en2"))) s=s->ifa_next;
    assert(!s);
}
static struct ifaddrs *findFamily(struct ifaddrs *head, const char *name, int family) {
    for(; head; head=head->ifa_next)
        if(!strcmp(head->ifa_name,name) && head->ifa_addr && head->ifa_addr->sa_family==family) return head;
    return NULL;
}
static void expectIP(struct ifaddrs *entry, int family, const char *text) {
    assert(entry && entry->ifa_addr && entry->ifa_addr->sa_family==family);
    unsigned char expected[16];assert(inet_pton(family,text,expected)==1);
    const void *actual=family==AF_INET ? (const void *)&((struct sockaddr_in *)entry->ifa_addr)->sin_addr :
        (const void *)&((struct sockaddr_in6 *)entry->ifa_addr)->sin6_addr;
    assert(!memcmp(actual,expected,family==AF_INET ? 4 : 16));
}
static void install(void) {
    shdw_fingerprint_interfaces_ready = NO; original_getifaddrs = NULL; original_fingerprint_freeifaddrs = NULL;
    shdw_fingerprint_native_getifaddrs = NULL; shdw_fingerprint_native_freeifaddrs = NULL;
    shdw_universal_fingerprint_interfaces([SHDWHookSession new]);
}
static void *worker(void *argument) { @autoreleasepool {
    (void)argument; appCaller = YES;
    for(unsigned i = 0; i < 100; i++) {
        struct ifaddrs *out = NULL; assert(!replaced_getifaddrs(&out) && errno == EINPROGRESS);
        assert(out); appCaller = NO; errno = ERANGE; shdw_fingerprint_freeifaddrs(out);
        assert(errno == ERANGE); appCaller = YES;
    }
    return NULL;
} }
int main(int argc,char **argv) { @autoreleasepool {
    savedConfiguration=@{@"Network":@{@"Privacy":@YES}};
    if(argc==2) {
        if(!strcmp(argv[1],"missing")) savedConfiguration=@{};
        else if(!strcmp(argv[1],"missing-field")) savedConfiguration=@{@"Network":@{}};
        else if(!strcmp(argv[1],"false")) savedConfiguration=@{@"Network":@{@"Privacy":@NO}};
        else if(!strcmp(argv[1],"number")) savedConfiguration=@{@"Network":@{@"Privacy":@1}};
        else if(!strcmp(argv[1],"invalid-network")) savedConfiguration=@{@"Network":@"bad"};
        else savedConfiguration=@{@"Network":@{@"Privacy":@"true"}};
    }
    assert(!SHDWFingerprintCopyInterfaces(nil, NULL, NULL) && errno == EINVAL);
    struct ifaddrs *out = (void *)1;
    assert(!SHDWFingerprintCopyInterfaces(@"", NULL, &out) && out == (void *)1 && errno == EINVAL);
    assert(!SHDWFingerprintCopyInterfaces(@"invalid.seed",NULL,&out) && out==(void *)1 && errno == ENOENT);
    assert(!SHDWFingerprintCopyInterfaces(@"missing.seed",NULL,&out) && out==(void *)1 && errno == ENOENT);
    assert(SHDWFingerprintCopyInterfaces(@"test.bundle", NULL, &out) && !out);
    NSData *seed = shdw_interface_seed(@"test.bundle");
    assert(seed.length == 32);
    for(unsigned i = 0; i < 1000; i++) {
        assert(SHDWFingerprintCopyInterfaces(@"test.bundle", NULL, &out));
        assert([seed isEqual:shdw_interface_seed(@"test.bundle")]);
    }
    assert(![seed isEqual:shdw_interface_seed(@"another.bundle")]);
    const char *v4s[] = {"127.0.0.1", "0.0.0.0", "224.0.0.1", "8.8.8.8", "10.20.30.40", "172.19.2.7", "192.168.8.4", "169.254.12.9", "100.79.3.2"};
    for(unsigned i = 0; i < 9; i++) { char name[32]; snprintf(name, sizeof(name), "unusual-%u", i); append(&nativeFixture, node(name, AF_INET, v4s[i])); }
    const char *v6s[] = {"::1", "::", "ff02::1", "fe80::1234", "fd12:3456:789a:bcde::1234", "2001:4860::1"};
    for(unsigned i = 0; i < 6; i++) { char name[32]; snprintf(name, sizeof(name), "v6-odd-%u", i); append(&nativeFixture, node(name, AF_INET6, v6s[i])); }
    struct ifaddrs *broadcast = find(nativeFixture, "unusual-4"); broadcast->ifa_flags |= IFF_BROADCAST;
    broadcast->ifa_broadaddr = address(AF_INET, "10.20.30.255");
    struct ifaddrs *peer = find(nativeFixture, "unusual-5"); peer->ifa_flags |= IFF_POINTOPOINT;
    peer->ifa_dstaddr = address(AF_INET, "172.19.2.1");
    peer = find(nativeFixture, "v6-odd-4"); peer->ifa_flags |= IFF_POINTOPOINT;
    peer->ifa_dstaddr = address(AF_INET6, "fd12:3456:789a:bcde::1235");
    ((struct sockaddr_in6 *)peer->ifa_dstaddr)->sin6_scope_id = 9;
    struct ifaddrs *loopback = node("loopback-linklocal", AF_INET6, "fe80::1");
    loopback->ifa_flags |= IFF_LOOPBACK;
    loopback->ifa_dstaddr = address(AF_INET6, "2001:4860::2"); append(&nativeFixture, loopback);
    loopback = node("loopback-global-alias", AF_INET6, "2001:4860::3");
    loopback->ifa_flags |= IFF_LOOPBACK; append(&nativeFixture, loopback);
    struct ifaddrs *link = calloc(1, sizeof(*link)); link->ifa_name = strdup("link-255");
    link->ifa_addr = calloc(1, 255); link->ifa_addr->sa_len = 255; link->ifa_addr->sa_family = AF_LINK;
    memset((unsigned char *)link->ifa_addr + 2, 0x5a, 253); link->ifa_data = calloc(1, sizeof(struct if_data));
    append(&nativeFixture, link);
    struct ifaddrs *wifi=node("en0",AF_INET,"172.16.19.213");
    wifi->ifa_flags|=IFF_BROADCAST;
    wifi->ifa_broadaddr=address(AF_INET,"172.16.19.255");append(&nativeFixture,wifi);
    append(&nativeFixture,node("en0",AF_INET6,"fe80::c33:c881:b55d:e076"));
    append(&nativeFixture,node("en2",AF_INET6,"fe80::14bd:4245:7f78:52c8"));
    struct ifaddrs *hiddenLink=calloc(1,sizeof(*hiddenLink));assert(hiddenLink);
    hiddenLink->ifa_name=strdup("en2");hiddenLink->ifa_addr=plainAddress(link->ifa_addr);
    hiddenLink->ifa_data=calloc(1,sizeof(struct if_data));append(&nativeFixture,hiddenLink);
    append(&nativeFixture,node("en2",AF_INET,"169.254.32.218"));
    append(&nativeFixture,node("en2",AF_INET,"10.20.30.40"));
    append(&nativeFixture,node("anpi0",AF_INET6,"fe80::286c:d8ff:fef5:5b83"));
    append(&nativeFixture,node("awdl0",AF_INET6,"fe80::1c3c:93ff:fe26:e0eb"));
    struct ifaddrs *duplicate=node("llw0",AF_INET6,"fe80::1c3c:93ff:fe26:e0eb");
    ((struct sockaddr_in6 *)duplicate->ifa_addr)->sin6_scope_id=12;append(&nativeFixture,duplicate);
    struct ifaddrs *embedded=node("embedded-scope",AF_INET6,"fe80:a::1c3c:93ff:fe26:e0eb");
    ((struct sockaddr_in6 *)embedded->ifa_addr)->sin6_scope_id=10;append(&nativeFixture,embedded);
    NSData *original = serialize(nativeFixture);
    if(argc==2) {
        install();assert(!shdw_fingerprint_interfaces_ready && !shdw_fingerprint_interface_mapping_enabled);
        assert(hookRequests==0 && configurationReads==1);
        assert(!replaced_getifaddrs(&out) && [serialize(out) isEqual:original]);
        shdw_fingerprint_freeifaddrs(out);
        savedConfiguration=@{@"Network":@{@"Privacy":@YES}};
        install();assert(!shdw_fingerprint_interfaces_ready && configurationReads==1);
        assert(!replaced_getifaddrs(&out) && [serialize(out) isEqual:original]);
        shdw_fingerprint_freeifaddrs(out);plainFree(nativeFixture);
        puts("network privacy: missing/disabled/invalid saved values stay native and frozen for this process");
        return 0;
    }
    allocationCount = 0;
    assert(SHDWFingerprintCopyInterfaces(@"test.bundle", nativeFixture, &out));
    long allocations = allocationCount; assert(allocations > 30);
    checkMapped(out, nativeFixture); assert([original isEqual:serialize(nativeFixture)]);
    assert(find(out, "unusual-3") && find(out, "v6-odd-5"));
    expectIP(findFamily(out,"en0",AF_INET),AF_INET,"172.16.19.213");
    assert(!find(out,"en2") && !find(out,"unusual-7"));
    expectIP(find(out,"anpi0"),AF_INET6,"fe80::fab5:8e32:be00:34be");
    expectIP(findFamily(out,"en0",AF_INET6),AF_INET6,"fe80::b359:4dfb:8a50:1872");
    expectIP(find(out,"awdl0"),AF_INET6,"fe80::6074:e385:d289:f578");
    expectIP(find(out,"llw0"),AF_INET6,"fe80::6074:e385:d289:f578");
    expectIP(find(out,"embedded-scope"),AF_INET6,"fe80:a::6074:e385:d289:f578");
    assert(((struct sockaddr_in6 *)find(out,"llw0")->ifa_addr)->sin6_scope_id==12);
    assert(((struct sockaddr_in6 *)find(out,"embedded-scope")->ifa_addr)->sin6_scope_id==10);
    assert(!memcmp(findFamily(out,"en0",AF_INET)->ifa_broadaddr,wifi->ifa_broadaddr,sizeof(struct sockaddr_in)));
    for(struct ifaddrs *n=out;n;n=n->ifa_next) {
        if(n->ifa_addr && n->ifa_addr->sa_family==AF_INET)
            assert(((struct sockaddr_in *)n->ifa_addr)->sin_port==htons(19));
        if(n->ifa_addr && n->ifa_addr->sa_family==AF_INET6)
            assert(((struct sockaddr_in6 *)n->ifa_addr)->sin6_port==htons(23));
    }
    for(unsigned i = 0; i < 3; i++) { char name[32]; snprintf(name, sizeof(name), "unusual-%u", i); assert(v4(find(out, name)) == v4(find(nativeFixture, name))); }
    for(unsigned i = 0; i < 3; i++) { char name[32]; snprintf(name, sizeof(name), "v6-odd-%u", i); assert(!memcmp(find(out,name)->ifa_addr, find(nativeFixture,name)->ifa_addr, sizeof(struct sockaddr_in6))); }
    assert((v4(find(out,"unusual-4")) & 0xff000000) == 0x0a000000);
    assert((v4(find(out,"unusual-5")) & 0xfff00000) == 0xac100000);
    assert((v4(find(out,"unusual-6")) & 0xffff0000) == 0xc0a80000);
    assert((v4(find(out,"unusual-8")) & 0xffc00000) == 0x64400000);
    broadcast = find(out,"unusual-4");
    assert(ntohl(((struct sockaddr_in *)broadcast->ifa_broadaddr)->sin_addr.s_addr) == ((v4(broadcast) & 0xffffff00) | 255));
    peer = find(out,"unusual-5");
    assert((ntohl(((struct sockaddr_in *)peer->ifa_dstaddr)->sin_addr.s_addr) & 0xffffff00) == (v4(peer) & 0xffffff00));
    peer = find(out,"v6-odd-4");
    assert(!memcmp(&((struct sockaddr_in6 *)peer->ifa_addr)->sin6_addr, &((struct sockaddr_in6 *)peer->ifa_dstaddr)->sin6_addr, 8));
    assert(((struct sockaddr_in6 *)peer->ifa_dstaddr)->sin6_scope_id == 9);
    struct sockaddr_in6 *local = (void *)find(out,"v6-odd-3")->ifa_addr;
    assert(IN6_IS_ADDR_LINKLOCAL(&local->sin6_addr) && local->sin6_scope_id == 7);
    assert(((struct sockaddr_in6 *)find(out,"v6-odd-4")->ifa_addr)->sin6_addr.s6_addr[0] == 0xfd);
    for(const char **name = (const char *[]){"loopback-linklocal", "loopback-global-alias", NULL}; *name; name++) {
        struct ifaddrs *copy = find(out, *name), *originalNode = find(nativeFixture, *name);
        assert(copy && !memcmp(copy->ifa_addr, originalNode->ifa_addr, originalNode->ifa_addr->sa_len));
        if(copy->ifa_dstaddr) assert(!memcmp(copy->ifa_dstaddr, originalNode->ifa_dstaddr, originalNode->ifa_dstaddr->sa_len));
    }
    assert(!memcmp(find(out,"link-255")->ifa_addr, link->ifa_addr, 255));
    struct ifaddrs *second = NULL;
    assert(SHDWFingerprintCopyInterfaces(@"test.bundle", nativeFixture, &second));
    assert([serialize(out) isEqual:serialize(second)] && out != second && out->ifa_addr != second->ifa_addr);
    NSData *mappedSnapshot=serialize(out);
    assert(SHDWFingerprintReleaseInterfaces(out) && SHDWFingerprintReleaseInterfaces(second));
    assert(SHDWFingerprintCopyInterfaces(@"another.bundle",nativeFixture,&second));
    assert(![mappedSnapshot isEqual:serialize(second)]);
    expectIP(findFamily(second,"en0",AF_INET),AF_INET,"172.16.19.213");
    assert(memcmp(find(second,"anpi0")->ifa_addr,find(nativeFixture,"anpi0")->ifa_addr,sizeof(struct sockaddr_in6)));
    assert(SHDWFingerprintReleaseInterfaces(second));
    struct ifaddrs *changing=node("en0",AF_INET,"172.16.19.213");
    assert(SHDWFingerprintCopyInterfaces(@"test.bundle",changing,&second));
    expectIP(second,AF_INET,"172.16.19.213");assert(SHDWFingerprintReleaseInterfaces(second));
    assert(inet_pton(AF_INET,"192.168.7.23",&((struct sockaddr_in *)changing->ifa_addr)->sin_addr)==1);
    assert(SHDWFingerprintCopyInterfaces(@"test.bundle",changing,&second));
    expectIP(second,AF_INET,"192.168.7.23");assert(SHDWFingerprintReleaseInterfaces(second));plainFree(changing);
    const char *masks[]={"0.0.0.0","255.0.0.0","255.255.0.0","255.255.255.0","255.255.255.128","255.255.255.254","255.255.255.255"};
    const unsigned lengths[]={4,5,6,7,8,8,8};
    for(unsigned i=0;i<7;i++) {
        struct ifaddrs *compact=node("compact",AF_INET,"192.168.44.23");
        struct sockaddr_in *netmask=(struct sockaddr_in *)compact->ifa_netmask;
        assert(inet_pton(AF_INET,masks[i],&netmask->sin_addr)==1);
        uint32_t mask=ntohl(netmask->sin_addr.s_addr);
        netmask->sin_len=lengths[i];
        if(i==1)netmask->sin_family=AF_UNSPEC;
        if(i<5) {
            compact->ifa_flags|=IFF_BROADCAST;
            compact->ifa_broadaddr=address(AF_INET,"192.168.44.255");
        }
        assert(SHDWFingerprintCopyInterfaces(@"test.bundle",compact,&second));
        checkMapped(second,compact);
        assert(shdw_interface_v4_mask(second->ifa_netmask)==mask);
        if(i<6)assert((v4(second)&mask)==(v4(compact)&mask));
        if(i<5)assert(ntohl(((struct sockaddr_in *)second->ifa_broadaddr)->sin_addr.s_addr)==((v4(second)&mask)|~mask));
        assert(SHDWFingerprintReleaseInterfaces(second));plainFree(compact);
    }
    struct ifaddrs *collision=node("point-collision",AF_INET,"172.19.2.16");
    collision->ifa_flags|=IFF_POINTOPOINT;
    collision->ifa_dstaddr=address(AF_INET,"172.19.2.20");
    NSData *collisionBefore=serialize(collision);
    out=(void *)1;
    assert(!SHDWFingerprintCopyInterfaces(@"test.bundle",collision,&out) && out==(void *)1 && errno==EADDRINUSE);
    assert([serialize(collision) isEqual:collisionBefore] && !shdw_interface_owned_lists);
    plainFree(collision);
    for(long i = 0; i < allocations; i++) {
        failAt = i; allocationCount = 0; out = (void *)1;
        assert(!SHDWFingerprintCopyInterfaces(@"test.bundle", nativeFixture, &out) && out == (void *)1 && errno == ENOMEM);
        assert(!shdw_interface_owned_lists && [original isEqual:serialize(nativeFixture)]);
    }
    failAt = -1;
    assert(!shdw_fingerprint_interface_mapping_enabled);
    install(); assert(shdw_fingerprint_interface_mapping_enabled && shdw_fingerprint_interfaces_ready && hookRequests == 2);
    assert(configurationReads==1);
    savedConfiguration=@{@"Network":@{@"Privacy":@NO}};
    hookRequests = 0;
    shdw_fingerprint_interface_mapping_enabled = NO;
    install(); assert(!shdw_fingerprint_interfaces_ready);
    assert(hookRequests == 0);
    assert(!shdw_sym_policy_lookup_fingerprint("getifaddrs") && !shdw_sym_policy_lookup_fingerprint("freeifaddrs"));
    assert(!replaced_getifaddrs(&out) && errno == EINPROGRESS && [original isEqual:serialize(out)]);
    shdw_fingerprint_freeifaddrs(out);
    shdw_fingerprint_interface_mapping_enabled = YES;
    install(); assert(shdw_fingerprint_interfaces_ready);
    assert(hookRequests == 2);
    assert(shdw_sym_policy_lookup_fingerprint("getifaddrs") == (void *)replaced_getifaddrs);
    assert(shdw_sym_policy_lookup_fingerprint("freeifaddrs") == (void *)shdw_fingerprint_freeifaddrs);
    assert(!shdw_sym_policy_lookup_fingerprint(NULL) && !shdw_sym_policy_lookup_fingerprint("unknown"));
    struct ifaddrs *beforeCollision=nativeFixture;
    nativeFixture=node("point-collision",AF_INET,"172.19.2.16");
    nativeFixture->ifa_flags|=IFF_POINTOPOINT;
    nativeFixture->ifa_dstaddr=address(AF_INET,"172.19.2.20");
    unsigned collisionFrees=nativeFrees;
    assert(replaced_getifaddrs(&out)==-1 && errno==EADDRINUSE && !out);
    assert(nativeFrees==collisionFrees+1);
    plainFree(nativeFixture);nativeFixture=beforeCollision;
    struct ifaddrs *unsupported=node("unsupported-data",AF_INET6,"fe80::1234");
    unsupported->ifa_data=calloc(1,sizeof(struct if_data));
    nativeFixture=unsupported;
    assert(replaced_getifaddrs(&out)==-1 && !out && errno==EPROTO);
    assert(!shdw_interface_owned_lists);
    plainFree(unsupported);nativeFixture=beforeCollision;
    for(NSString *bundle in @[@"missing.seed",@"invalid.seed"]) {
        callerBundle=bundle;
        unsigned before=nativeFrees;
        assert(replaced_getifaddrs(&out)==-1 && !out && errno==ENOENT);
        assert(nativeFrees==before+1 && !shdw_interface_owned_lists);
    }
    callerBundle=@"test.bundle";
    for(long i = 0; i < allocations; i++) {
        failAt = i; allocationCount = 0; unsigned freed = nativeFrees;
        assert(replaced_getifaddrs(&out) == -1 && errno == ENOMEM && !out);
        assert(nativeFrees == freed + 1 && !shdw_interface_owned_lists);
    }
    failAt = -1; unsigned freed = nativeFrees;
    assert(!replaced_getifaddrs(&out) && errno == EINPROGRESS && nativeFrees == freed + 1);
    appCaller = NO; errno = EBUSY; shdw_fingerprint_freeifaddrs(out);
    assert(errno == EBUSY && nativeFrees == freed + 1);
    assert(!replaced_getifaddrs(&out) && [original isEqual:serialize(out)]);
    shdw_fingerprint_freeifaddrs(out); appCaller = YES;
    internalDepth = 2; assert(!replaced_getifaddrs(&out) && [original isEqual:serialize(out)]);
    shdw_fingerprint_freeifaddrs(out); assert(internalDepth == 2); internalDepth = 0;
    nativeStatus = -1; out = (void *)1; assert(replaced_getifaddrs(&out) == -1 && errno == EINPROGRESS && out == (void *)1); nativeStatus = 0;
    struct ifaddrs *saved = nativeFixture; nativeFixture = NULL;
    assert(!replaced_getifaddrs(&out) && !out && errno == EINPROGRESS); nativeFixture = saved;
    struct ifaddrs *global = node("global-only", AF_INET6, "2001:4860::9");
    nativeFixture = global;
    assert(!replaced_getifaddrs(&out) && out && !out->ifa_next && errno == EINPROGRESS);
    assert(memcmp(out->ifa_addr,global->ifa_addr,sizeof(struct sockaddr_in6)));
    shdw_fingerprint_freeifaddrs(out);
    plainFree(global); nativeFixture = saved;
    struct ifaddrs *hidden=node("hidden-only",AF_INET6,"fe80::1234");
    append(&hidden,node("hidden-only",AF_INET,"169.254.1.23"));
    struct ifaddrs *hiddenBefore=plainClone(hidden);
    nativeFixture=hidden;
    unsigned beforeHiddenFree=nativeFrees;
    assert(!replaced_getifaddrs(&out) && !out && errno==EINPROGRESS);
    assert(nativeFrees==beforeHiddenFree+1 && !shdw_interface_owned_lists);
    assert([serialize(hidden) isEqual:serialize(hiddenBefore)]);
    plainFree(hiddenBefore);plainFree(hidden);nativeFixture=saved;
    for(const char **ip=(const char *[]){"169.254.0.1","169.254.255.254",NULL};*ip;ip++) {
        struct ifaddrs *boundary=node("boundary",AF_INET,*ip);
        out=(void *)1;
        assert(SHDWFingerprintCopyInterfaces(@"test.bundle",boundary,&out) && !out);
        plainFree(boundary);
    }
    for(const char **ip=(const char *[]){"169.253.32.218","169.255.32.218",NULL};*ip;ip++) {
        struct ifaddrs *neighbor=node("neighbor",AF_INET,*ip);
        assert(SHDWFingerprintCopyInterfaces(@"test.bundle",neighbor,&out) && out);
        assert(SHDWFingerprintReleaseInterfaces(out));plainFree(neighbor);
    }
    failGetInstall = YES; install(); assert(!shdw_sym_policy_lookup_fingerprint("getifaddrs"));
    assert(!replaced_getifaddrs(&out) && out); shdw_fingerprint_freeifaddrs(out); failGetInstall = NO;
    failFreeInstall = YES; install(); assert(!shdw_fingerprint_interfaces_ready); failFreeInstall = NO;
    missingSymbols = YES; install(); assert(!shdw_fingerprint_interfaces_ready); missingSymbols = NO; install();
    // Independent single-family fixtures and randomized names/counts.
    for(unsigned family = 0; family < 2; family++) for(unsigned count = 1; count <= 40; count += 13) {
        struct ifaddrs *list = NULL;
        for(unsigned i = 0; i < count; i++) { char name[64], ip[64];
            snprintf(name,sizeof(name),"random-%08x-%u", arc4random(),i);
            if(family) snprintf(ip,sizeof(ip),"fd12:3456::%x",i + 1); else snprintf(ip,sizeof(ip),"192.168.3.%u",i + 1);
            append(&list,node(name,family ? AF_INET6 : AF_INET,ip)); }
        assert(SHDWFingerprintCopyInterfaces(@"random.bundle",list,&out)); checkMapped(out,list);
        unsigned total = 0; for(struct ifaddrs *n=out;n;n=n->ifa_next) total++; assert(total == count);
        assert(SHDWFingerprintReleaseInterfaces(out)); plainFree(list);
    }
    pthread_t workers[6]; for(unsigned i=0;i<6;i++) assert(!pthread_create(&workers[i],NULL,worker,NULL));
    for(unsigned i=0;i<6;i++) assert(!pthread_join(workers[i],NULL));
    assert(!shdw_interface_owned_lists && [original isEqual:serialize(nativeFixture)]);
    plainFree(nativeFixture); nativeFixture = NULL;
    assert(configurationReads==1);
    puts("fingerprint interfaces: Wi-Fi IPv4 passthrough/changes, stable address vectors, duplicate IPv6 and scoped forms, whole-interface link-local filtering, compact masks, explicit mapping errors, cloning, native scope, errno, OOM and concurrency passed");
} }
'''
with tempfile.TemporaryDirectory(prefix="shadow-interface-test-") as tmp:
    src = Path(tmp) / "test.m"
    binary = Path(tmp) / "test"
    src.write_text(prefix + policy + middle + config_fixture + wrapper + suffix)
    subprocess.run(["xcrun", "clang", "-fobjc-arc", "-fblocks", "-Wall", "-Wextra", "-Werror",
        "-fsanitize=address,undefined", "-pthread", "-framework", "Foundation", "-I", str(root / "src/ShadowCore.dylib/policy"), str(src), "-o", str(binary)], check=True)
    for _ in range(2):
        subprocess.run([str(binary)], check=True)
    for mode in ["missing","missing-field","false","number","invalid-network","string"]:
        subprocess.run([str(binary),mode],check=True)
