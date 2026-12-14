#import "InstalledApplications.h"
#import "ApplicationEligibility.h"
#import "Appearance/Theme.h"
#import <objc/message.h>
@interface UIImage (SHDWApplicationIcon)
+ (UIImage *)_applicationIconImageForBundleIdentifier:(NSString *)bundleIdentifier format:(NSInteger)format scale:(CGFloat)scale;
@end
@implementation SHDWInstalledApplication
@end
@implementation SHDWInstalledApplications
+ (NSArray<SHDWInstalledApplication *> *)applications {
    // UI callers share one sorted list across tabs. Registration is filtered separately.
    static NSArray<SHDWInstalledApplication *> *cached;
    static NSTimeInterval loadedAt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (NSString *name in @[UIApplicationDidEnterBackgroundNotification, UIApplicationDidReceiveMemoryWarningNotification]) {
            [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *note) { cached = nil; }];
        }
    });
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (!cached || now - loadedAt >= 10) {
        cached = [self scanApplications];
        loadedAt = now;
    }
    return cached;
}
+ (NSArray<SHDWInstalledApplication *> *)scanApplications {
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    SEL workspaceSelector = NSSelectorFromString(@"defaultWorkspace"), appsSelector = NSSelectorFromString(@"allApplications");
    if (![workspaceClass respondsToSelector:workspaceSelector]) return @[];
    id workspace = ((id(*)(id,SEL))objc_msgSend)(workspaceClass, workspaceSelector);
    if (![workspace respondsToSelector:appsSelector]) return @[];
    NSArray *proxies = ((id(*)(id,SEL))objc_msgSend)(workspace, appsSelector);
    NSMutableDictionary *applications = [NSMutableDictionary dictionary];
    for (id proxy in proxies) {
        @try {
            NSString *identifier = [proxy valueForKey:@"applicationIdentifier"];
            id bundleURL = [proxy valueForKey:@"bundleURL"];
            if (![bundleURL isKindOfClass:NSURL.class]) continue;
            NSString *path = [bundleURL path];
            if (!SHDWApplicationIsEligible(identifier, path)) continue;
            SHDWInstalledApplication *app = [SHDWInstalledApplication new]; app.bundleIdentifier = identifier;
            id name = [proxy valueForKey:@"localizedName"]; app.name = [name isKindOfClass:NSString.class] && [name length] ? name : identifier;
            app.bundleURL = bundleURL;
            applications[identifier] = app;
        } @catch (__unused NSException *exception) { continue; }
    }
    return [[applications allValues] sortedArrayUsingComparator:^NSComparisonResult(SHDWInstalledApplication *a, SHDWInstalledApplication *b) { NSComparisonResult order = [a.name localizedCaseInsensitiveCompare:b.name]; return order == NSOrderedSame ? [a.bundleIdentifier compare:b.bundleIdentifier] : order; }];
}
+ (UIImage *)iconForApplication:(SHDWInstalledApplication *)app {
    if (!app) return SHDWSymbol(@"app.fill", 40);
    static NSCache<SHDWInstalledApplication *, UIImage *> *icons;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        icons = [NSCache new];
        icons.countLimit = 64;
    });
    UIImage *icon = [icons objectForKey:app];
    if (icon) return icon;
    icon = [self loadIconForApplication:app];
    if (icon) [icons setObject:icon forKey:app];
    return icon ?: SHDWSymbol(@"app.fill", 40);
}
+ (UIImage *)loadIconForApplication:(SHDWInstalledApplication *)app {
    if ([UIImage respondsToSelector:@selector(_applicationIconImageForBundleIdentifier:format:scale:)]) {
        UIImage *icon = [UIImage _applicationIconImageForBundleIdentifier:app.bundleIdentifier format:2 scale:UIScreen.mainScreen.scale]; if (icon) return icon;
    }
    NSBundle *bundle = app.bundleURL ? [NSBundle bundleWithURL:app.bundleURL] : nil;
    NSDictionary *icons = bundle.infoDictionary[@"CFBundleIcons"][@"CFBundlePrimaryIcon"];
    NSArray *names = icons[@"CFBundleIconFiles"] ?: bundle.infoDictionary[@"CFBundleIconFiles"];
    for (NSString *name in [names reverseObjectEnumerator]) { NSString *path = [bundle pathForResource:name ofType:nil]; UIImage *icon = path ? [UIImage imageWithContentsOfFile:path] : nil; if (icon) return icon; }
    return nil;
}
@end
