#!/usr/bin/env python3
"""Optional UIKit test. Requires Xcode with an iOS simulator runtime.

Only a disposable device in a private CoreSimulator set is used.
"""
import json
from pathlib import Path
import platform
import plistlib
import subprocess
import tempfile


APP = Path(__file__).resolve().parents[1] / "src/Shadow.app"
CELL = APP / "Screens/Backup"
BUNDLE = "local.backup.cell.test"
PROBE = r"""
#import <UIKit/UIKit.h>
#import "BackupListCell.h"
#import "Appearance/Theme.h"
#import "Services/BackupPresentation.h"
UIColor *SHDWInk(void) { return UIColor.labelColor; }
UIColor *SHDWAccent(void) { return UIColor.systemTealColor; }
UIColor *SHDWDestructiveColor(void) { return UIColor.systemRedColor; }
NSString *SHDWText(NSString *key) { return key; }
UIImage *SHDWSymbol(NSString *name, CGFloat size) { return [UIImage systemImageNamed:name withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:size]]; }
NSString *SHDWBackupRegionIndicator(NSDictionary *snapshot) { return snapshot[@"region"]; }
NSString *SHDWBackupBusinessStatusTitle(NSString *status) { return status; }
NSString *SHDWBackupStatusTitle(NSString *status) { return status; }
static void Finish(NSString *message, int code) {
    NSString *file = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/result.txt"];
    [message writeToFile:file atomically:YES encoding:NSUTF8StringEncoding error:nil];
    exit(code);
}
static void Check(BOOL ok, NSInteger line) {
    if (!ok) Finish([NSString stringWithFormat:@"FAIL cell test line %ld", (long)line], 2);
}
#define EXPECT(a) Check((a), __LINE__)
@interface Probe : UIResponder <UIApplicationDelegate, UIWindowSceneDelegate>
@property(nonatomic,strong) UIWindow *window;
@property(nonatomic) NSUInteger taps;
@end
@implementation Probe
- (void)tap:(UIButton *)sender {
    EXPECT([sender.accessibilityIdentifier isEqual:@"backup.business.B"]);
    self.taps++;
}
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    (void)session; (void)options;
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [UIViewController new];
    [self.window makeKeyAndVisible];
    dispatch_async(dispatch_get_main_queue(), ^{ [self run]; });
}
- (void)run {
    SHDWBackupListCell *cell = [[SHDWBackupListCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"cell"];
    cell.frame=CGRectMake(0, 100, 340, 60);
    [self.window.rootViewController.view addSubview:cell];
    [cell.businessButton addTarget:self action:@selector(tap:) forControlEvents:UIControlEventTouchUpInside];
    NSDate *when = [NSDate dateWithTimeIntervalSince1970:1728022200];
    NSTimeZone.defaultTimeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    NSDictionary *rich = @{@"idfv":@"A", @"title":@"A title", @"digest":@"1234567890ABCDEFxy",
        @"date":when, @"orderedAt":when, @"region":@"GB", @"status":@"backup_failed", @"owner":@"rv", @"businessStatus":@"ordered"};
    NSDictionary *minimal = @{@"idfv":@"B", @"title":@"B title", @"status":@"backed_up"};
    UILabel *detail = [cell valueForKey:@"detail"], *region=[cell valueForKey:@"region"], *digest=[cell valueForKey:@"digest"], *ordered=[cell valueForKey:@"ordered"];
    UIImageView *current = [cell valueForKey:@"current"], *storage=[cell valueForKey:@"storage"], *owner=[cell valueForKey:@"owner"];
    NSLayoutConstraint *width=[cell valueForKey:@"orderedWidth"], *space=[cell valueForKey:@"orderedSpacing"], *businessWidth=[cell valueForKey:@"businessWidth"];
    NSUInteger initialSubviews=cell.contentView.subviews.count;
    for (int i=0; i<12; i++) {
        [cell configureWithSnapshot:rich current:YES]; [cell layoutIfNeeded];
        EXPECT(!region.hidden && [region.text isEqual:@"GB"] && !current.hidden);
        EXPECT([owner.accessibilityLabel isEqual:@"Controlled by RV"] && [digest.text isEqual:@"12345678…CDEFxy"]);
        EXPECT([cell.actionsButton.accessibilityIdentifier isEqual:@"backup.actions.A"]);
        EXPECT(!cell.businessButton.enabled && [cell.businessButton.currentTitle isEqual:@"ordered"]);
        EXPECT(width.constant>0 && space.constant==-4 && [ordered.text isEqual:SHDWBackupDate(when)]);
        EXPECT(detail.numberOfLines==2 && [detail.text containsString:@"backup_failed"]);
        EXPECT(cell.contentView.subviews.count==initialSubviews);
        int shift=(i%2==0?8:0);
        NSString *before = [ordered.text copy];
        NSTimeZone.defaultTimeZone = [NSTimeZone timeZoneForSecondsFromGMT:shift*3600];
        [NSNotificationCenter.defaultCenter postNotificationName:@[NSSystemTimeZoneDidChangeNotification, NSCurrentLocaleDidChangeNotification, UIApplicationSignificantTimeChangeNotification][i%3] object:nil];
        NSDateFormatter *expected = [NSDateFormatter new]; expected.dateFormat=@"MM-dd HH:mm";
        EXPECT([ordered.text isEqual:[expected stringFromDate:when]] && ![ordered.text isEqual:before]);
        [cell prepareForReuse];
        [cell configureWithSnapshot:@{@"idfv":@"C", @"unavailable":@YES, @"activeWithoutBackup":@YES} current:NO];
        [cell layoutIfNeeded];
        EXPECT(storage.hidden && !cell.businessButton.enabled && [detail.textColor isEqual:UIColor.systemRedColor]);
        EXPECT([detail.text isEqual:@"Backup unavailable"] && detail.numberOfLines==1);
        [cell configureWithSnapshot:@{@"idfv":@"D", @"activeWithoutBackup":@YES, @"restorePending":@YES} current:NO];
        [cell layoutIfNeeded];
        EXPECT(!storage.hidden && !cell.businessButton.enabled && !detail.text.length);
        [cell prepareForReuse]; EXPECT(!cell.snapshot);
        [cell configureWithSnapshot:minimal current:NO]; [cell layoutIfNeeded]; EXPECT(cell.snapshot==minimal);
        EXPECT([cell.accessibilityIdentifier isEqual:@"backup.snapshot.B"] && [cell.actionsButton.accessibilityLabel hasPrefix:@"B title"]);
        EXPECT([owner.accessibilityIdentifier isEqual:@"backup.owner.B"] && [owner.accessibilityLabel isEqual:@"Controlled by phone"]);
        EXPECT(region.hidden && !region.text.length && !region.accessibilityIdentifier && current.hidden);
        EXPECT(storage.hidden && [detail.textColor isEqual:UIColor.secondaryLabelColor] && detail.numberOfLines==1);
        EXPECT(![detail.text containsString:@"backup_failed"] && [digest.text isEqual:@"—"] && !ordered.text.length);
        EXPECT(width.constant==0 && space.constant==0 && businessWidth.constant==22 && !cell.businessButton.currentTitle.length);
        EXPECT([ordered.accessibilityIdentifier isEqual:@"backup.ordered-at.B"] && cell.businessButton.enabled);
        [cell.businessButton sendActionsForControlEvents:UIControlEventTouchUpInside];
        EXPECT(self.taps==(NSUInteger)i+1);
    }
    Finish(@"PASS 48 UIKit configurations, 12 date changes, 12 single taps", 0);
}
@end
int main(int argc, char **argv) { @autoreleasepool { return UIApplicationMain(argc,argv,nil,NSStringFromClass(Probe.class)); } }
"""


def run(*args, timeout=60, check=True):
    return subprocess.run(args, check=check, text=True, stdout=subprocess.PIPE, timeout=timeout).stdout.strip()


def verify(tmp):
    devices = tmp / "devices"
    devices.mkdir()
    sim = ["xcrun", "simctl", "--set", devices]
    runtimes = json.loads(run(*sim, "list", "--json", "runtimes"))["runtimes"]
    ios = [r for r in runtimes if r["isAvailable"] and r["name"].startswith("iOS ")]
    if not ios:
        raise SystemExit("Install an iOS simulator runtime in Xcode to run the optional UIKit test")
    runtime = max(ios, key=lambda r: tuple(map(int, r["version"].split("."))))
    model = next(d for d in runtime["supportedDeviceTypes"] if d["productFamily"] == "iPhone")

    app = tmp / "Probe.app"
    app.mkdir()
    (tmp / "Probe.m").write_text(PROBE)
    (app / "Info.plist").write_bytes(plistlib.dumps(dict(
        CFBundleIdentifier=BUNDLE, CFBundleExecutable="Probe", CFBundleName="Probe", CFBundleVersion="1",
        CFBundlePackageType="APPL", CFBundleShortVersionString="1.0", UILaunchScreen={},
        UIApplicationSceneManifest={"UISceneConfigurations": {"UIWindowSceneSessionRoleApplication": [
            {"UISceneConfigurationName": "Probe", "UISceneDelegateClassName": "Probe"}
        ]}},
    )))
    sdk = ["xcrun", "--sdk", "iphonesimulator"]
    target = f"{platform.machine()}-apple-ios{runtime['version']}-simulator"
    run(*sdk, "clang", "-target", target, "-fobjc-arc", "-fblocks", "-Wall", "-Wextra", "-Werror",
        "-isysroot", run(*sdk, "--show-sdk-path"),
        "-I", APP, "-I", CELL, "-framework", "UIKit", "-framework", "Foundation", "-framework", "CoreGraphics",
        CELL / "BackupListCell.m", tmp / "Probe.m", "-o", app / "Probe")
    run("codesign", "--force", "--sign", "-", app)
    device = run(*sim, "create", "BackupCell-test", model["identifier"], runtime["identifier"])
    try:
        run(*sim, "bootstatus", device, "-b", timeout=240)
        run(*sim, "install", device, app)
        run(*sim, "launch", "--console", device, BUNDLE)
        container = Path(run(*sim, "get_app_container", device, BUNDLE, "data"))
        result = (container / "Documents/result.txt").read_text()
        if not result.startswith("PASS "):
            raise SystemExit(result)
        print(result)
    finally:
        run(*sim, "shutdown", device, check=False)
        run(*sim, "delete", device)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="shadow-backup-cell-") as directory:
        verify(Path(directory))
