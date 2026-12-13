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
assert policy.count('[NSProcessInfo processInfo].systemUptime') == 1
policy = policy.replace('[NSProcessInfo processInfo].systemUptime', 'testUptime')
assert policy.count('shdw_interface_native_boot_uuid(),') == 1
policy = policy.replace('shdw_interface_native_boot_uuid(),', 'testBootUUID,')
local_policy = (root / "src/ShadowCore.dylib/policy/FingerprintLocalAddresses.m").read_text()
local_policy = "\n".join(line for line in local_policy.splitlines() if not line.startswith("#import"))
local_hooks = (root / "src/ShadowCore.dylib/hooks/Universal/FingerprintLocalAddresses.x").read_text()
local_hooks = "\n".join(line for line in local_hooks.splitlines() if not line.startswith("#import"))
wrapper = (root / "src/ShadowCore.dylib/hooks/Universal/FingerprintInterfaces.x").read_text()
wrapper = "\n".join(line for line in wrapper.splitlines() if not line.startswith("#import"))
local_hooks = local_hooks.replace("sysctl((int *)mib", "testRouteQuery((int *)mib")
local_hooks = local_hooks.replace('if_nametoindex("en0")', "7")
assert "usesNetworkPrivacyForConfiguration:" in wrapper
configuration_source=(root / "src/Shadow.framework/Fingerprint/Configuration.m").read_text()
start=configuration_source.index("+ (BOOL)usesNetworkPrivacyForConfiguration:")
end=configuration_source.index("{",start)+1
depth=1
while depth:
    depth+=(configuration_source[end]=="{")-(configuration_source[end]=="}")
    end+=1
privacy_method=configuration_source[start:end]
settings_source = (root / "src/Shadow.framework/Settings.m").read_text()
def settings_function(signature):
    start = settings_source.index(signature)
    end = settings_source.index("{", start) + 1
    depth = 1
    while depth:
        depth += (settings_source[end] == "{") - (settings_source[end] == "}")
        end += 1
    return settings_source[start:end]

boot_helpers = r'''
#include <sys/stat.h>
static const NSInteger kSHDWBootOffsetLimit=86400;
static const double testNativeBoot=1600000000.25;
static double SHDWNativeBootTimestamp(void) { return testNativeBoot; }
static NSString *SHDWNativeBootSessionUUID(void) { return @"00112233-4455-6677-8899-AABBCCDDEEFF"; }
static int testBootStat(struct stat *info) {
    memset(info,0,sizeof(*info));info->st_birthtimespec.tv_sec=1500000000;return 0;
}
''' + settings_function("static BOOL SHDWFingerprintBootOffsetBounds(").replace(
    'stat("/private/var", &info)', 'testBootStat(&info)') + "\n" + settings_function(
    "static NSDictionary *SHDWFingerprintBootSnapshot(").replace(
    '[[NSDate date] timeIntervalSince1970]', '(testNativeBoot + testUptime)')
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
#import <Network/Network.h>
#include <string.h>
static NSDictionary *testBootData;
static NSDictionary *testStoredBootData;
static NSUUID *testBootUUID;
static double testUptime;
NSDictionary *SHDWFingerprintData(NSString *bundleID) {
    if([bundleID isEqual:@"invalid.seed"]) return @{@"InterfaceSeed":@"01234567890123456789012345678901"};
    if([bundleID isEqual:@"missing.seed"]) return @{};
    unsigned char bytes[32];
    memset(bytes, [bundleID isEqual:@"another.bundle"] ? 2 : 1, sizeof(bytes));
    if([bundleID hasPrefix:@"seed."]) memset(bytes, [[bundleID substringFromIndex:5] intValue], sizeof(bytes));
    NSMutableDictionary *data=[@{@"InterfaceSeed": [NSData dataWithBytes:bytes length:sizeof(bytes)]} mutableCopy];
    if(testBootData) [data addEntriesFromDictionary:testBootData];
    return data;
}
NSDictionary *SHDWFingerprintInterfaceProfile(NSString *bundleID) {
    if(testStoredBootData) return testStoredBootData;
    return SHDWFingerprintData(bundleID);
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
static NSData *routeNativeData;
static unsigned routeCalls;
static int routeResult;
static int testRouteQuery(int *,u_int,void *,size_t *,void *,size_t);
static int testLocalSocket(int,struct sockaddr *,socklen_t *);
static nw_endpoint_t testLocalPath(nw_path_t) NW_RETURNS_RETAINED;
static unsigned duplicateLocalRegistrations;
static int nativeExistingIoctl(int fd,unsigned long request,...) { (void)fd;(void)request;return 0; }

static int (*original_ioctl)(int,unsigned long,...);
static int (*original_sysctl)(int *,u_int,void *,size_t *,void *,size_t);
int replaced_ioctl(int fd,unsigned long request,...) { (void)fd;(void)request;return 0; }
int replaced_sysctl(int *mib,u_int count,void *out,size_t *length,void *in,size_t inlen) {
    return original_sysctl ? original_sysctl(mib,count,out,length,in,inlen) : -1;
}

static int nativeStatus;
static unsigned nativeGets, nativeFrees;
static unsigned hookRequests;
void *shdw_sym_policy_lookup_local_addresses(const char *name);
static BOOL failGetInstall, failFreeInstall, missingSymbols;
static BOOL shdw_fingerprint_is_enabled(void) { return YES; }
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
    if(!strcmp(name,"nw_endpoint_create_address"))return (void *)nw_endpoint_create_address;
    if(!strcmp(name,"nw_endpoint_get_address"))return (void *)nw_endpoint_get_address;
    if(!strcmp(name,"nw_path_copy_effective_local_endpoint"))return (void *)testLocalPath;
    assert(0); return NULL;
}
#define dlsym fakeDlsym
@interface SHDWHookSession : NSObject
- (BOOL)hookRebindSymbol:(NSString *)name withReplacement:(void *)replacement outOldPtr:(void **)cell;
- (BOOL)performWhenTargetAvailable:(BOOL (^)(SHDWHookSession *))attempt;
@end
@implementation SHDWHookSession
- (BOOL)performWhenTargetAvailable:(BOOL (^)(SHDWHookSession *))attempt { return attempt(self); }
- (BOOL)hookRebindSymbol:(NSString *)name withReplacement:(void *)replacement outOldPtr:(void **)cell {
    hookRequests++;
    assert(replacement && cell);
    if([name isEqual:@"ioctl"] || [name isEqual:@"sysctl"]) {
        duplicateLocalRegistrations++;*cell=replacement;return YES;
    }
    if([name isEqual:@"getsockname"]) {*cell=(void *)testLocalSocket;return YES;}
    if([name isEqual:@"nw_path_copy_effective_local_endpoint"]) {*cell=(void *)testLocalPath;return YES;}
    BOOL get = [name isEqual:@"getifaddrs"];
    BOOL fail = get ? failGetInstall : failFreeInstall;
    *cell = fail ? NULL : get ? (void *)nativeGet : (void *)nativeFree;
    return !fail;
}
@end
'''
suffix = r'''
void *shdw_sym_policy_lookup_local_addresses(const char *name);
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
        if(!s) {
            for(; n; n=n->ifa_next) assert(!strcmp(n->ifa_name,"pdp_ip0"));
            break;
        }
        assert(s && !strcmp(n->ifa_name, s->ifa_name));
        assert(n != s && n->ifa_name != s->ifa_name && n->ifa_flags == s->ifa_flags);
        if(n->ifa_addr) assert(n->ifa_addr != s->ifa_addr);
        if(n->ifa_netmask) {
            assert(n->ifa_netmask != s->ifa_netmask);
            if(!strcmp(n->ifa_name,"en0") && n->ifa_addr && n->ifa_addr->sa_family==AF_INET)
                assert(shdw_interface_v4_mask(n->ifa_netmask)==0xffffff00);
            else assert(!memcmp(n->ifa_netmask,s->ifa_netmask,s->ifa_netmask->sa_len));
        }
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

static int testRouteQuery(int *mib,u_int count,void *value,size_t *length,void *newp,size_t newlen) {
    (void)mib;assert(count==6 && !newp && !newlen && internalDepth);routeCalls++;
    errno=EINPROGRESS;
    if(routeResult)return routeResult;
    if(value && *length<routeNativeData.length){errno=ENOMEM;return -1;}
    if(value)memcpy(value,routeNativeData.bytes,routeNativeData.length);
    *length=routeNativeData.length;return 0;
}
static BOOL mapRouteFixture(NSString *bundle,void *buffer,size_t length,unsigned index) {
    NSData *mapped=SHDWFingerprintCopyRouteAddresses(bundle,buffer,length,index);
    if(!mapped || mapped.length!=length)return NO;
    if(length)memcpy(buffer,mapped.bytes,length);
    return YES;
}
static struct sockaddr_in localSocketAddress;
static int localSocketResult;
static int testLocalSocket(int fd, struct sockaddr *out, socklen_t *length) {
    (void)fd;errno=EINPROGRESS;
    if(localSocketResult)return localSocketResult;
    if(out && length) { memcpy(out,&localSocketAddress,MIN(*length,(socklen_t)sizeof(localSocketAddress)));*length=sizeof(localSocketAddress); }
    return 0;
}
static nw_endpoint_t testLocalPath(nw_path_t path) NW_RETURNS_RETAINED;
static nw_endpoint_t testLocalPath(nw_path_t path) {
    (void)path;return nw_endpoint_create_address((const struct sockaddr *)&localSocketAddress);
}
static void checkLocalQueries(void) {
    uint32_t expected=0;assert(SHDWFingerprintWiFiIPv4(@"test.bundle",&expected));
    struct ifreq request={0};strlcpy(request.ifr_name,"en0",sizeof(request.ifr_name));
    struct sockaddr_in real=*(struct sockaddr_in *)findFamily(nativeFixture,"en0",AF_INET)->ifa_addr;
    memcpy(&request.ifr_addr,&real,sizeof(real));
    assert(SHDWFingerprintMapInterfaceQuery(@"test.bundle",SIOCGIFADDR,&request));
    assert(ntohl(((struct sockaddr_in *)&request.ifr_addr)->sin_addr.s_addr)==expected);
    assert(SHDWFingerprintMapInterfaceQuery(@"test.bundle",SIOCGIFNETMASK,&request));
    assert(ntohl(((struct sockaddr_in *)&request.ifr_addr)->sin_addr.s_addr)==0xffffff00);
    assert(SHDWFingerprintMapInterfaceQuery(@"test.bundle",SIOCGIFBRDADDR,&request));
    assert(ntohl(((struct sockaddr_in *)&request.ifr_addr)->sin_addr.s_addr)==((expected&0xffffff00)|255));
    struct ifreq entries[2]={request,request};
    memcpy(&entries[0].ifr_addr,&real,sizeof(real));memcpy(&entries[1].ifr_addr,&real,sizeof(real));strlcpy(entries[1].ifr_name,"pdp_ip0",IFNAMSIZ);
    struct ifconf configuration={.ifc_len=sizeof(entries),.ifc_buf=(char *)entries};
    assert(SHDWFingerprintMapInterfaceQuery(@"test.bundle",SIOCGIFCONF,&configuration));
    assert(ntohl(((struct sockaddr_in *)&entries[0].ifr_addr)->sin_addr.s_addr)==expected);
    assert(!memcmp(&entries[1].ifr_addr,&real,sizeof(real)));
    unsigned char route[sizeof(struct ifa_msghdr)+3*sizeof(struct sockaddr_in)]={0};
    struct ifa_msghdr header={.ifam_msglen=sizeof(route),.ifam_version=5,.ifam_type=0x0c,.ifam_flags=IFF_BROADCAST,
        .ifam_addrs=(1<<2)|(1<<5)|(1<<7),.ifam_index=7};
    memcpy(route,&header,sizeof(header));
    for(unsigned i=0;i<3;i++)memcpy(route+sizeof(header)+i*sizeof(real),&real,sizeof(real));
    unsigned char before[sizeof(route)];memcpy(before,route,sizeof(route));
    assert(mapRouteFixture(@"test.bundle",route,sizeof(route),8));assert(!memcmp(before,route,sizeof(route)));
    assert(mapRouteFixture(@"test.bundle",route,sizeof(route),7));
    struct sockaddr_in mapped;memcpy(&mapped,route+sizeof(header)+sizeof(real),sizeof(mapped));
    assert(ntohl(mapped.sin_addr.s_addr)==expected && mapped.sin_port==real.sin_port);
    memcpy(&mapped,route+sizeof(header),sizeof(mapped));assert(ntohl(mapped.sin_addr.s_addr)==0xffffff00);
    memcpy(&mapped,route+sizeof(header)+2*sizeof(real),sizeof(mapped));assert(ntohl(mapped.sin_addr.s_addr)==((expected&0xffffff00)|255));
    for(size_t i=1;i<sizeof(route);i++)assert(!mapRouteFixture(@"test.bundle",before,i,7));
    shdw_local_native_interfaces=nativeGet;shdw_local_native_free=nativeFree;shdw_local_original_socket=testLocalSocket;
    shdw_local_original_path=testLocalPath;shdw_local_create_endpoint=nw_endpoint_create_address;shdw_local_endpoint_address=nw_endpoint_get_address;
    shdw_local_addresses_enabled=YES;
    localSocketAddress=real;
    struct sockaddr_in output={0};socklen_t length=sizeof(output);
    assert(!shdw_local_socket(3,(struct sockaddr *)&output,&length) && errno==EINPROGRESS);
    assert(ntohl(output.sin_addr.s_addr)==expected && output.sin_port==real.sin_port && length==sizeof(output));
    assert(shdw_sym_policy_lookup_fingerprint("getsockname")== (void *)&shdw_local_socket);
    nw_endpoint_t endpoint=shdw_local_path(NULL);
    const struct sockaddr_in *endpointAddress=(const void *)nw_endpoint_get_address(endpoint);
    assert(endpointAddress && ntohl(endpointAddress->sin_addr.s_addr)==expected && endpointAddress->sin_port==real.sin_port);
    memcpy(&request.ifr_addr,&real,sizeof(real));errno=EBUSY;
    shdw_fingerprint_local_ioctl(SIOCGIFADDR,&request,(void *)1);
    assert(errno==EBUSY && ntohl(((struct sockaddr_in *)&request.ifr_addr)->sin_addr.s_addr)==expected);
    for(unsigned disabled=0;disabled<3;disabled++) {
        shdw_local_addresses_enabled=disabled!=0;appCaller=disabled!=1;internalDepth=disabled==2;
        length=sizeof(output);assert(!shdw_local_socket(3,(struct sockaddr *)&output,&length));
        assert(!memcmp(&output,&real,sizeof(real)));
        endpoint=shdw_local_path(NULL);assert(!memcmp(nw_endpoint_get_address(endpoint),&real,sizeof(real)));
    }
    internalDepth=0;appCaller=YES;shdw_local_addresses_enabled=YES;
    length=4;memset(&output,0xaa,sizeof(output));
    assert(!shdw_local_socket(3,(struct sockaddr *)&output,&length) && length==sizeof(output));
    assert(output.sin_addr.s_addr==0xaaaaaaaa);
    localSocketResult=-1;length=sizeof(output);memset(&output,0,sizeof(output));
    assert(shdw_local_socket(3,(struct sockaddr *)&output,&length)==-1 && errno==EINPROGRESS && !output.sin_addr.s_addr);localSocketResult=0;
    assert(inet_pton(AF_INET,"8.8.8.8",&localSocketAddress.sin_addr)==1);
    length=sizeof(output);assert(!shdw_local_socket(3,(struct sockaddr *)&output,&length));assert(output.sin_addr.s_addr==localSocketAddress.sin_addr.s_addr);
    routeNativeData=[NSData dataWithBytes:before length:sizeof(before)];
    int mib[]={CTL_NET,PF_ROUTE,0,AF_INET,NET_RT_IFLIST,0},result=99;
    size_t routeLength=sizeof(route);
    assert(shdw_fingerprint_local_mib_query(mib,6,route,&routeLength,NULL,0,(void *)1,&result));
    assert(result==0 && errno==EINPROGRESS && routeLength==sizeof(route));
    memcpy(&mapped,route+sizeof(header)+sizeof(real),sizeof(mapped));assert(ntohl(mapped.sin_addr.s_addr)==expected);
    routeLength=0;assert(shdw_fingerprint_local_mib_query(mib,6,NULL,&routeLength,NULL,0,(void *)1,&result) && result==0 && routeLength==sizeof(route));
    routeLength=1;assert(shdw_fingerprint_local_mib_query(mib,6,route,&routeLength,NULL,0,(void *)1,&result) && result==-1 && errno==ENOMEM);
    routeNativeData=[NSData dataWithBytes:before length:5];routeLength=sizeof(route);
    assert(shdw_fingerprint_local_mib_query(mib,6,route,&routeLength,NULL,0,(void *)1,&result) && result==-1 && errno==EPROTO);
    assert(result==-1);
    unsigned char compact[sizeof(header)+8+2*sizeof(real)]={0};
    header.ifam_msglen=sizeof(compact);memcpy(compact,&header,sizeof(header));
    memcpy(compact+sizeof(header),&real,8);compact[sizeof(header)]=6;compact[sizeof(header)+1]=AF_UNSPEC;
    compact[sizeof(header)+4]=255;compact[sizeof(header)+5]=255;
    memcpy(compact+sizeof(header)+8,&real,sizeof(real));memcpy(compact+sizeof(header)+8+sizeof(real),&real,sizeof(real));
    routeNativeData=[NSData dataWithBytes:compact length:sizeof(compact)];
    routeLength=0;assert(shdw_fingerprint_local_mib_query(mib,6,NULL,&routeLength,NULL,0,(void *)1,&result) && result==0 && routeLength==sizeof(route));
    routeLength=sizeof(compact);assert(shdw_fingerprint_local_mib_query(mib,6,route,&routeLength,NULL,0,(void *)1,&result) && result==-1 && errno==ENOMEM && routeLength==sizeof(route));
    routeLength=sizeof(route);assert(shdw_fingerprint_local_mib_query(mib,6,route,&routeLength,NULL,0,(void *)1,&result) && result==0);
    memcpy(&mapped,route+sizeof(header),sizeof(mapped));assert(ntohl(mapped.sin_addr.s_addr)==0xffffff00);
    memcpy(&mapped,route+sizeof(header)+sizeof(real),sizeof(mapped));assert(ntohl(mapped.sin_addr.s_addr)==expected);
    unsigned calls=routeCalls;appCaller=NO;assert(!shdw_fingerprint_local_mib_query(mib,6,route,&routeLength,NULL,0,(void *)1,&result));appCaller=YES;
    assert(!shdw_fingerprint_local_mib_query(mib,6,route,&routeLength,(void *)1,1,(void *)1,&result) && routeCalls==calls);
    routeNativeData=nil;
    original_ioctl=nativeExistingIoctl;original_sysctl=testRouteQuery;
    unsigned oldHooks=hookRequests,oldReads=configurationReads;
    shdw_universal_fingerprint_local_addresses([SHDWHookSession new]);
    assert(original_ioctl==nativeExistingIoctl && original_sysctl==testRouteQuery && !duplicateLocalRegistrations);
    original_ioctl=NULL;original_sysctl=NULL;
    shdw_universal_fingerprint_local_addresses([SHDWHookSession new]);
    assert(!original_ioctl && !original_sysctl && !duplicateLocalRegistrations);
    original_ioctl=nativeExistingIoctl;original_sysctl=testRouteQuery;
    hookRequests=oldHooks;configurationReads=oldReads;
    shdw_local_addresses_enabled=NO;
    puts("local address queries: shared ioctl/socket/route/Network endpoint address, native scope, ports, lengths, malformed route messages and errno passed");
}

static uint32_t expectCellular(struct ifaddrs *head) {
    struct ifaddrs *cellular = NULL;
    for(struct ifaddrs *n=head;n;n=n->ifa_next) {
        if(strcmp(n->ifa_name,"pdp_ip0") || !n->ifa_addr || n->ifa_addr->sa_family!=AF_INET ||
           n->ifa_addr->sa_len<sizeof(struct sockaddr_in) || !shdw_interface_v4_unicast(v4(n))) continue;
        assert(!cellular); cellular=n;
    }
    assert(cellular && cellular->ifa_addr->sa_len==sizeof(struct sockaddr_in));
    assert((v4(cellular)&0xffc00000)==0x64400000);
    assert(cellular->ifa_flags==(IFF_UP|IFF_RUNNING|IFF_POINTOPOINT|IFF_MULTICAST));
    assert(cellular->ifa_netmask && cellular->ifa_netmask->sa_family==AF_INET &&
        cellular->ifa_netmask->sa_len==sizeof(struct sockaddr_in));
    assert(((struct sockaddr_in *)cellular->ifa_netmask)->sin_addr.s_addr==htonl(UINT32_MAX));
    assert(!cellular->ifa_dstaddr && !cellular->ifa_data);
    assert(!((struct sockaddr_in *)cellular->ifa_addr)->sin_port);
    return v4(cellular);
}
static NSData *expectCellularV6(struct ifaddrs *head) {
    struct ifaddrs *cellular=NULL;
    for(struct ifaddrs *n=head;n;n=n->ifa_next) {
        if(strcmp(n->ifa_name,"pdp_ip0") ||
           !shdw_interface_cellular_address_valid(n->ifa_addr,AF_INET6)) continue;
        assert(!cellular);cellular=n;
    }
    assert(cellular);
    struct sockaddr_in6 *a=(void *)cellular->ifa_addr;
    assert(a->sin6_len==sizeof(*a) && (a->sin6_addr.s6_addr[0]&0xe0)==0x20);
    assert(!IN6_IS_ADDR_UNSPECIFIED(&a->sin6_addr) && !IN6_IS_ADDR_LOOPBACK(&a->sin6_addr));
    assert(!IN6_IS_ADDR_MULTICAST(&a->sin6_addr) && !IN6_IS_ADDR_LINKLOCAL(&a->sin6_addr));
    uint16_t allocation=((uint16_t)a->sin6_addr.s6_addr[0]<<8)|(a->sin6_addr.s6_addr[1]&0xf0);
    assert(allocation==0x2400 || allocation==0x2600 || allocation==0x2800 ||
        allocation==0x2a00 || allocation==0x2c00);
    assert(!a->sin6_port && !a->sin6_scope_id);
    assert(cellular->ifa_flags==(IFF_UP|IFF_RUNNING|IFF_POINTOPOINT|IFF_MULTICAST));
    struct sockaddr_in6 *m=(void *)cellular->ifa_netmask;
    assert(m && m->sin6_family==AF_INET6 && m->sin6_len==sizeof(*m));
    const unsigned char expected[16]={255,255,255,255,255,255,255,255,0,0,0,0,0,0,0,0};
    assert(!memcmp(m->sin6_addr.s6_addr,expected,sizeof(expected)));
    assert(!cellular->ifa_dstaddr && !cellular->ifa_data);
    return [NSData dataWithBytes:&a->sin6_addr length:sizeof(a->sin6_addr)];
}
static void checkCellularFixtures(void) {
    uint32_t stable=0;
    NSData *stableV6=nil;
    for(unsigned mode=0;mode<14;mode++) {
        struct ifaddrs *fixture=NULL, *out=NULL, *other=NULL;
        if(mode) {
            fixture=node(mode==7 ? "pdp_ip1" : "pdp_ip0",AF_INET,"0.0.0.0");
            if(mode==1) { free(fixture->ifa_addr);fixture->ifa_addr=NULL; }
            if(mode==3) fixture->ifa_addr->sa_len=2;
            if(mode==4) fixture->ifa_addr->sa_family=AF_LINK;
            if(mode==5 || mode>=9) {
                free(fixture->ifa_addr);
                fixture->ifa_addr=address(AF_INET6,mode==9 ? "::" : mode==10 ? "fe80::1234" : "2001:4860::1234");
            }
            if(mode==6) { free(fixture->ifa_addr);fixture->ifa_addr=address(AF_INET,"169.254.1.23"); }
            if(mode==8 || mode==11 || mode==13) {
                struct ifaddrs *valid=node("pdp_ip0",AF_INET,"100.79.3.2");
                if(mode==8) { plainFree(fixture);fixture=valid; } else append(&fixture,valid);
            }
            if(mode==12) fixture->ifa_addr->sa_len=2;
        }
        if(mode==13) {
            struct ifaddrs *before=node("en-before",AF_INET,"192.168.3.4");
            before->ifa_next=fixture;fixture=before;
            append(&fixture,node("en-after",AF_INET6,"2001:4860::9"));
        }
        NSData *before=serialize(fixture);
        allocationCount=0;
        assert(SHDWFingerprintCopyInterfaces(@"test.bundle",fixture,&out));
        long count=allocationCount;
        if(!mode) { stable=expectCellular(out);stableV6=expectCellularV6(out); }
        if(mode!=8 && mode!=11 && mode!=13) assert(expectCellular(out)==stable);
        else {
            struct ifaddrs *v4node=findFamily(out,"pdp_ip0",AF_INET);
            assert(v4node && v4(v4node)==shdw_interface_v4(shdw_interface_seed(@"test.bundle"),0x644f0302,0xffffff00));
        }
        if(mode!=5 && mode!=11 && mode!=13) assert([expectCellularV6(out) isEqual:stableV6]);
        else {
            struct in6_addr expected;
            assert(inet_pton(AF_INET6,"2001:4860::1234",&expected)==1);
            shdw_interface_v6(shdw_interface_seed(@"test.bundle"),&expected);
            struct ifaddrs *v6node=findFamily(out,"pdp_ip0",AF_INET6);
            assert(v6node && !memcmp(&((struct sockaddr_in6 *)v6node->ifa_addr)->sin6_addr,&expected,sizeof(expected)));
        }
        if(mode==4) assert(out->ifa_addr->sa_family==AF_LINK);
        if(mode==10) {
            struct ifaddrs *local=findFamily(out,"pdp_ip0",AF_INET6);
            assert(IN6_IS_ADDR_LINKLOCAL(&((struct sockaddr_in6 *)local->ifa_addr)->sin6_addr));
        }
        if(mode==13) {
            assert(!strcmp(out->ifa_name,"en-before"));
            assert(!strcmp(out->ifa_next->ifa_name,"pdp_ip0"));
            assert(!strcmp(out->ifa_next->ifa_next->ifa_name,"pdp_ip0"));
            assert(!strcmp(out->ifa_next->ifa_next->ifa_next->ifa_name,"en-after"));
        }
        if(mode==1 || mode==2 || mode==3) assert(out->ifa_addr->sa_family==AF_INET && v4(out)==stable);
        assert(SHDWFingerprintCopyInterfaces(@"another.bundle",fixture,&other));
        if(mode!=8 && mode!=11 && mode!=13) assert(expectCellular(other)!=stable);
        if(mode!=5 && mode!=11 && mode!=13) assert(![expectCellularV6(other) isEqual:stableV6]);
        assert(SHDWFingerprintReleaseInterfaces(other));
        assert([before isEqual:serialize(fixture)]);
        assert(SHDWFingerprintReleaseInterfaces(out) && !shdw_interface_owned_lists);
        for(long i=0;i<count;i++) {
            failAt=i;allocationCount=0;out=(void *)1;
            assert(!SHDWFingerprintCopyInterfaces(@"test.bundle",fixture,&out));
            assert(errno==ENOMEM && out==(void *)1 && !shdw_interface_owned_lists);
            assert([before isEqual:serialize(fixture)]);
        }
        failAt=-1;plainFree(fixture);
    }
    struct ifaddrs *group=node("en-before",AF_INET,"192.168.3.4");
    append(&group,node("pdp_ip0",AF_INET,"100.79.3.2"));
    append(&group,node("en-after",AF_INET6,"2001:4860::9"));
    struct ifaddrs *groupCopy=NULL;
    assert(SHDWFingerprintCopyInterfaces(@"test.bundle",group,&groupCopy));
    assert(!strcmp(groupCopy->ifa_name,"en-before"));
    struct ifaddrs *groupV4=groupCopy->ifa_next, *groupV6=groupV4->ifa_next;
    assert(!strcmp(groupV4->ifa_name,"pdp_ip0") && groupV4->ifa_addr->sa_family==AF_INET);
    assert(!strcmp(groupV6->ifa_name,"pdp_ip0") && groupV6->ifa_addr->sa_family==AF_INET6);
    assert(!strcmp(groupV6->ifa_next->ifa_name,"en-after") && !groupV6->ifa_next->ifa_next);
    assert([expectCellularV6(groupCopy) isEqual:stableV6]);
    assert(SHDWFingerprintReleaseInterfaces(groupCopy));plainFree(group);
    for(unsigned i=0;i<256;i++) {
        struct ifaddrs *generated=NULL, *repeated=NULL;
        NSString *bundle=[NSString stringWithFormat:@"seed.%u",i];
        assert(SHDWFingerprintCopyInterfaces(bundle,NULL,&generated));
        NSData *ip6=expectCellularV6(generated);
        assert(SHDWFingerprintCopyInterfaces(bundle,NULL,&repeated));
        assert([ip6 isEqual:expectCellularV6(repeated)]);
        assert([serialize(generated) isEqual:serialize(repeated)]);
        assert(SHDWFingerprintReleaseInterfaces(generated) && SHDWFingerprintReleaseInterfaces(repeated));
    }
    struct ifaddrs *sample=NULL;
    assert(SHDWFingerprintCopyInterfaces(@"test.bundle",NULL,&sample));
    char ip4[INET_ADDRSTRLEN],ip6[INET6_ADDRSTRLEN];
    assert(inet_ntop(AF_INET,&((struct sockaddr_in *)sample->ifa_addr)->sin_addr,ip4,sizeof(ip4)));
    assert(inet_ntop(AF_INET6,&((struct sockaddr_in6 *)sample->ifa_next->ifa_addr)->sin6_addr,ip6,sizeof(ip6)));
    printf("cellular sample: pdp_ip0 IPv4=%s/32 IPv6=%s/64\n",ip4,ip6);
    assert(SHDWFingerprintReleaseInterfaces(sample));
}
static void install(void) {
    shdw_fingerprint_interfaces_ready = NO; original_getifaddrs = NULL; original_fingerprint_freeifaddrs = NULL;
    shdw_fingerprint_native_getifaddrs = NULL; shdw_fingerprint_native_freeifaddrs = NULL;
    shdw_universal_fingerprint_interfaces([SHDWHookSession new]);
}
static NSDictionary *sessionResult(const struct ifaddrs *source) {
    struct ifaddrs *out=NULL;
    assert(SHDWFingerprintCopyInterfaces(@"test.bundle",source,&out));
    struct ifaddrs *ip4=findFamily(out,"pdp_ip0",AF_INET), *ip6=findFamily(out,"pdp_ip0",AF_INET6);
    assert(ip4 && ip6);
    NSDictionary *result=@{@"v4":@(v4(ip4)),
        @"v6":[NSData dataWithBytes:&((struct sockaddr_in6 *)ip6->ifa_addr)->sin6_addr length:16],
        @"snapshot":serialize(out)};
    assert(SHDWFingerprintReleaseInterfaces(out));return result;
}
static void checkCellularSessions(void) {
    NSDictionary *boot=@{@"BootTimeOffset":@600,@"NativeBootTimestamp":@1600000000.25,
        @"BootSessionUUID":@"01234567-89AB-CDEF-0123-456789ABCDEF"};
    testBootData=boot;testUptime=600;
    NSDictionary *first=sessionResult(NULL);
    for(unsigned hour=0;hour<24;hour++) {
        testUptime=600+hour*3600;
        assert([sessionResult(NULL) isEqual:first]);
    }
    testUptime=600+36*3600;
    NSDictionary *second=sessionResult(NULL);
    assert(![first[@"v4"] isEqual:second[@"v4"]] && ![first[@"v6"] isEqual:second[@"v6"]]);
    assert([[first[@"v6"] subdataWithRange:NSMakeRange(0,4)]
        isEqual:[second[@"v6"] subdataWithRange:NSMakeRange(0,4)]]);
    unsigned low=24*3600-1,high=36*3600;
    while(high-low>1) {
        unsigned mid=low+(high-low)/2;testUptime=600+mid;
        if([sessionResult(NULL) isEqual:first])low=mid;else high=mid;
    }
    unsigned firstBoundary=high;
    testUptime=600+high-0.01;assert([sessionResult(NULL) isEqual:first]);
    testUptime=600+high;assert([sessionResult(NULL) isEqual:second]);
    testUptime=600+high+0.01;assert([sessionResult(NULL) isEqual:second]);
    low=48*3600-1;high=60*3600;
    while(high-low>1) {
        unsigned mid=low+(high-low)/2;testUptime=600+mid;
        if([sessionResult(NULL) isEqual:second])low=mid;else high=mid;
    }
    assert(high-firstBoundary>=12*3600 && high-firstBoundary<=36*3600);
    testUptime=600+high;
    assert(![sessionResult(NULL) isEqual:second]);
    testUptime=600;
    testBootData=[boot mutableCopy];
    assert([sessionResult(NULL) isEqual:first]);
    NSMutableDictionary *changed=[boot mutableCopy];changed[@"BootTimeOffset"]=@601;
    testBootData=changed;assert(![sessionResult(NULL) isEqual:first]);
    changed=[boot mutableCopy];changed[@"NativeBootTimestamp"]=@1600000100.25;
    testBootData=changed;assert([sessionResult(NULL) isEqual:first]);
    changed=[boot mutableCopy];changed[@"BootSessionUUID"]=@"01234567-89AB-CDEF-0123-456789ABCDE0";
    testBootData=changed;assert(![sessionResult(NULL) isEqual:first]);
    changed=[boot mutableCopy];changed[@"BootSessionUUID"]=[boot[@"BootSessionUUID"] lowercaseString];
    testBootData=changed;assert([sessionResult(NULL) isEqual:first]);
    changed=[boot mutableCopy];changed[@"BootTimeOffset"]=@0;
    testUptime=100;NSDictionary *earlySnapshot=SHDWFingerprintBootSnapshot(changed);
    assert([earlySnapshot[@"BootTimeOffset"] integerValue]==-3501);
    testStoredBootData=changed;
    testBootData=earlySnapshot;NSDictionary *early=sessionResult(NULL);
    testUptime=200;NSDictionary *laterSnapshot=SHDWFingerprintBootSnapshot(changed);
    assert([laterSnapshot[@"BootTimeOffset"] integerValue]==-3401);
    testBootData=laterSnapshot;assert([sessionResult(NULL) isEqual:early]);
    testUptime=4000;testBootData=SHDWFingerprintBootSnapshot(changed);
    assert([testBootData[@"BootTimeOffset"] integerValue]==0);
    assert([sessionResult(NULL) isEqual:early]);
    testUptime=firstBoundary;
    testBootData=earlySnapshot;NSDictionary *sameInstant=sessionResult(NULL);
    testBootData=laterSnapshot;assert([sessionResult(NULL) isEqual:sameInstant]);
    testBootData=SHDWFingerprintBootSnapshot(changed);
    assert([sessionResult(NULL) isEqual:sameInstant]);
    testStoredBootData=nil;testBootData=boot;testUptime=600;
    NSUUID *previousBoot=testBootUUID;
    testBootUUID=[[NSUUID alloc] initWithUUIDString:@"00112233-4455-6677-8899-AABBCCDDEE00"];
    assert(![sessionResult(NULL) isEqual:first]);
    testBootUUID=previousBoot;assert([sessionResult(NULL) isEqual:first]);
    testBootData=nil;
    NSDictionary *fallback=sessionResult(NULL);
    for(NSString *field in @[@"BootTimeOffset",@"BootSessionUUID"]) {
        changed=[boot mutableCopy];[changed removeObjectForKey:field];testBootData=changed;
        assert([sessionResult(NULL) isEqual:fallback]);
    }
    for(id invalid in @[@(NAN),@(INFINITY),@90000,@1.5,@"600",NSNull.null]) {
        changed=[boot mutableCopy];changed[@"BootTimeOffset"]=invalid;testBootData=changed;
        assert([sessionResult(NULL) isEqual:fallback]);
    }
    for(id invalid in @[@(NAN),@(INFINITY),@(-1),@1e12,@"1600000000",NSNull.null]) {
        changed=[boot mutableCopy];changed[@"NativeBootTimestamp"]=invalid;testBootData=changed;
        assert([sessionResult(NULL) isEqual:first]);
    }
    changed=[boot mutableCopy];changed[@"BootSessionUUID"]=@"bad-uuid";testBootData=changed;
    assert([sessionResult(NULL) isEqual:fallback]);
    testBootData=boot;
    testBootUUID=nil;assert([sessionResult(NULL) isEqual:fallback]);testBootUUID=previousBoot;
    for(unsigned i=0;i<4;i++) {
        testUptime=(double[]){NAN,INFINITY,-1,1e12}[i];
        assert([sessionResult(NULL) isEqual:fallback]);
    }
    testUptime=600;
    struct ifaddrs *native=node("pdp_ip0",AF_INET,"100.79.3.2");
    append(&native,node("pdp_ip0",AF_INET6,"2001:4860::1234"));
    append(&native,node("en0",AF_INET,"192.168.3.4"));
    NSDictionary *mapped=sessionResult(native);
    testUptime=600+36*3600;
    assert([sessionResult(native) isEqual:mapped]);plainFree(native);
    native=node("pdp_ip0",AF_INET,"100.79.3.2");
    testUptime=600;mapped=sessionResult(native);
    testUptime=600+36*3600;NSDictionary *partial=sessionResult(native);
    assert([mapped[@"v4"] isEqual:partial[@"v4"]] && ![mapped[@"v6"] isEqual:partial[@"v6"]]);
    plainFree(native);
    testUptime=600;
    allocationCount=0;struct ifaddrs *out=NULL;
    assert(SHDWFingerprintCopyInterfaces(@"test.bundle",NULL,&out));
    long count=allocationCount;assert(SHDWFingerprintReleaseInterfaces(out));
    for(long i=0;i<count;i++) {
        failAt=i;allocationCount=0;out=(void *)1;
        assert(!SHDWFingerprintCopyInterfaces(@"test.bundle",NULL,&out) && errno==ENOMEM && out==(void *)1);
        assert(!shdw_interface_owned_lists);
    }
    failAt=-1;
    struct in_addr ip4a={htonl([first[@"v4"] unsignedIntValue])},ip4b={htonl([second[@"v4"] unsignedIntValue])};
    char v4a[INET_ADDRSTRLEN],v4b[INET_ADDRSTRLEN],v6a[INET6_ADDRSTRLEN],v6b[INET6_ADDRSTRLEN];
    assert(inet_ntop(AF_INET,&ip4a,v4a,sizeof(v4a)) && inet_ntop(AF_INET,&ip4b,v4b,sizeof(v4b)));
    assert(inet_ntop(AF_INET6,[first[@"v6"] bytes],v6a,sizeof(v6a)) &&
        inet_ntop(AF_INET6,[second[@"v6"] bytes],v6b,sizeof(v6b)));
    printf("cellular sessions: first boundary=%us, IPv4 %s -> %s, IPv6 %s -> %s\n",
        firstBoundary,v4a,v4b,v6a,v6b);
    testBootData=nil;testUptime=0;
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
    testBootUUID=[[NSUUID alloc] initWithUUIDString:@"00112233-4455-6677-8899-AABBCCDDEEFF"];
    errno=ECHILD;(void)shdw_interface_native_boot_uuid();assert(errno==ECHILD);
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
    checkCellularFixtures();
    checkCellularSessions();
    assert(SHDWFingerprintCopyInterfaces(@"test.bundle", NULL, &out));
    expectCellular(out);expectCellularV6(out);assert(SHDWFingerprintReleaseInterfaces(out));
    NSData *seed = shdw_interface_seed(@"test.bundle");
    assert(seed.length == 32);
    for(unsigned i = 0; i < 1000; i++) {
        assert(SHDWFingerprintCopyInterfaces(@"test.bundle", NULL, &out));
        expectCellular(out);expectCellularV6(out);assert(SHDWFingerprintReleaseInterfaces(out));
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
    if(argc==1)checkLocalQueries();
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
    expectIP(findFamily(out,"en0",AF_INET),AF_INET,"172.25.18.183");
    uint32_t wifiAddress=v4(findFamily(out,"en0",AF_INET));
    assert((wifiAddress & 0xfff00000)==0xac100000 && (wifiAddress & 255)>=2 && (wifiAddress & 255)<=254);
    assert(!find(out,"en2") && !find(out,"unusual-7"));
    expectIP(find(out,"anpi0"),AF_INET6,"fe80::fab5:8e32:be00:34be");
    expectIP(findFamily(out,"en0",AF_INET6),AF_INET6,"fe80::b359:4dfb:8a50:1872");
    expectIP(find(out,"awdl0"),AF_INET6,"fe80::6074:e385:d289:f578");
    expectIP(find(out,"llw0"),AF_INET6,"fe80::6074:e385:d289:f578");
    expectIP(find(out,"embedded-scope"),AF_INET6,"fe80:a::6074:e385:d289:f578");
    assert(((struct sockaddr_in6 *)find(out,"llw0")->ifa_addr)->sin6_scope_id==12);
    assert(((struct sockaddr_in6 *)find(out,"embedded-scope")->ifa_addr)->sin6_scope_id==10);
    struct ifaddrs *mappedWifi=findFamily(out,"en0",AF_INET);
    assert(shdw_interface_v4_mask(mappedWifi->ifa_netmask)==0xffffff00);
    assert(ntohl(((struct sockaddr_in *)mappedWifi->ifa_broadaddr)->sin_addr.s_addr)==((wifiAddress & 0xffffff00)|255));
    for(struct ifaddrs *n=out;n;n=n->ifa_next) {
        if(!strcmp(n->ifa_name,"pdp_ip0")) continue;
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
    assert(v4(findFamily(second,"en0",AF_INET))!=wifiAddress);
    assert(memcmp(find(second,"anpi0")->ifa_addr,find(nativeFixture,"anpi0")->ifa_addr,sizeof(struct sockaddr_in6)));
    assert(SHDWFingerprintReleaseInterfaces(second));
    struct ifaddrs *changing=node("en0",AF_INET,"172.16.19.213");
    assert(SHDWFingerprintCopyInterfaces(@"test.bundle",changing,&second));
    assert(v4(second)==wifiAddress);assert(SHDWFingerprintReleaseInterfaces(second));
    assert(inet_pton(AF_INET,"192.168.7.23",&((struct sockaddr_in *)changing->ifa_addr)->sin_addr)==1);
    assert(SHDWFingerprintCopyInterfaces(@"test.bundle",changing,&second));
    assert(v4(second)==wifiAddress);assert(SHDWFingerprintReleaseInterfaces(second));
    free(changing->ifa_netmask);changing->ifa_netmask=NULL;
    assert(SHDWFingerprintCopyInterfaces(@"test.bundle",changing,&second));
    assert(v4(second)==wifiAddress && shdw_interface_v4_mask(second->ifa_netmask)==0xffffff00);
    assert(SHDWFingerprintReleaseInterfaces(second));plainFree(changing);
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
    assert(!replaced_getifaddrs(&out) && out && errno == EINPROGRESS);
    expectCellular(out);shdw_fingerprint_freeifaddrs(out);nativeFixture = saved;
    struct ifaddrs *global = node("global-only", AF_INET6, "2001:4860::9");
    nativeFixture = global;
    assert(!replaced_getifaddrs(&out) && out && out->ifa_next && out->ifa_next->ifa_next && !out->ifa_next->ifa_next->ifa_next && errno == EINPROGRESS);
    expectCellular(out);
    assert(memcmp(out->ifa_addr,global->ifa_addr,sizeof(struct sockaddr_in6)));
    shdw_fingerprint_freeifaddrs(out);
    plainFree(global); nativeFixture = saved;
    struct ifaddrs *hidden=node("hidden-only",AF_INET6,"fe80::1234");
    append(&hidden,node("hidden-only",AF_INET,"169.254.1.23"));
    struct ifaddrs *hiddenBefore=plainClone(hidden);
    nativeFixture=hidden;
    unsigned beforeHiddenFree=nativeFrees;
    assert(!replaced_getifaddrs(&out) && out && out->ifa_next && !out->ifa_next->ifa_next && errno==EINPROGRESS);
    expectCellular(out);shdw_fingerprint_freeifaddrs(out);
    assert(nativeFrees==beforeHiddenFree+1 && !shdw_interface_owned_lists);
    assert([serialize(hidden) isEqual:serialize(hiddenBefore)]);
    plainFree(hiddenBefore);plainFree(hidden);nativeFixture=saved;
    for(const char **ip=(const char *[]){"169.254.0.1","169.254.255.254",NULL};*ip;ip++) {
        struct ifaddrs *boundary=node("boundary",AF_INET,*ip);
        out=(void *)1;
        assert(SHDWFingerprintCopyInterfaces(@"test.bundle",boundary,&out) && out && out->ifa_next && !out->ifa_next->ifa_next);
        expectCellular(out);expectCellularV6(out);assert(SHDWFingerprintReleaseInterfaces(out));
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
        unsigned total = 0; for(struct ifaddrs *n=out;n;n=n->ifa_next) total++; assert(total == count+2);
        expectCellular(out);
        assert(SHDWFingerprintReleaseInterfaces(out)); plainFree(list);
    }
    pthread_t workers[6]; for(unsigned i=0;i<6;i++) assert(!pthread_create(&workers[i],NULL,worker,NULL));
    for(unsigned i=0;i<6;i++) assert(!pthread_join(workers[i],NULL));
    assert(!shdw_interface_owned_lists && [original isEqual:serialize(nativeFixture)]);
    plainFree(nativeFixture); nativeFixture = NULL;
    assert(configurationReads==1);
    puts("fingerprint interfaces: cellular dual-stack completion, seeded private Wi-Fi IPv4 stability across source changes, stable address vectors, duplicate IPv6 and scoped forms, whole-interface link-local filtering, compact masks, explicit mapping errors, cloning, native scope, errno, OOM and concurrency passed");
} }
'''
with tempfile.TemporaryDirectory(prefix="shadow-interface-test-") as tmp:
    src = Path(tmp) / "test.m"
    binary = Path(tmp) / "test"
    src.write_text(prefix + policy + "\n" + local_policy + middle + config_fixture + wrapper + "\n" + local_hooks + boot_helpers + suffix)
    subprocess.run(["xcrun", "clang", "-fobjc-arc", "-fblocks", "-Wall", "-Wextra", "-Werror",
        "-fsanitize=address,undefined", "-pthread", "-framework", "Foundation", "-framework", "Network", "-I", str(root / "src/ShadowCore.dylib/policy"), str(src), "-o", str(binary)], check=True)
    for _ in range(2):
        subprocess.run([str(binary)], check=True)
    for mode in ["missing","missing-field","false","number","invalid-network","string"]:
        subprocess.run([str(binary),mode],check=True)
