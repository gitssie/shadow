#!/usr/bin/env python3
"""Exercise the production business editor with Foundation control doubles."""
from pathlib import Path
import subprocess
import sys
import tempfile

if sys.platform != "darwin":
    raise SystemExit("This optional check requires macOS Foundation")
root = Path(__file__).resolve().parents[1]
editor = (root / "src/Shadow.app/Screens/Backup/BackupBusinessViewController.m").read_text()
sheet = (root / "src/Shadow.app/Views/SheetViewController.m").read_text()


def method(source, signature):
    start = source.index(signature)
    end = source.index("{", start) + 1
    depth = 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[start:end]


assert 'self.noteField.text = self.snapshot[@"businessNote"] ?: @""' in editor
assert 'self.snapshot[@"note"]' not in editor
assert "tableHeaderView" not in (root / "src/Shadow.app/Screens/Backup/BackupViewController.m").read_text()
presentation = (root / "src/Shadow.app/Services/BackupPresentation.m").read_text()
bounds = method(presentation, "NSDictionary<NSString *, NSNumber *> *SHDWBackupOrderDateBounds(")
prefix = r'''
#import <Foundation/Foundation.h>
#import "SHDWAppStateBusiness.h"
#include <assert.h>
static NSString *SHDWText(NSString *value) { return value; }
static BOOL busy;
static void UIAccessibilityPostNotification(NSInteger kind, id value) { (void)kind; (void)value; }
enum { UIAccessibilityAnnouncementNotification };
@interface SHDWOperationCoordinator : NSObject
+ (BOOL)isRunning;
@end
@implementation SHDWOperationCoordinator
+ (BOOL)isRunning { return busy; }
@end
@interface Control : NSObject
@property BOOL on, hidden, enabled, userInteractionEnabled;
@property NSInteger tag;
@property(copy) NSString *text;
@property(strong) NSDate *date;
- (BOOL)endEditing:(BOOL)force;
@end
@implementation Control
- (BOOL)endEditing:(BOOL)force { return force; }
@end
#define UIButton Control
@interface Editor : NSObject
@property(copy) NSString *businessStatus;
@property(strong) Control *hasOrderDate, *orderDate, *noteField, *errorLabel, *saveButton, *view;
@property BOOL suggestedOrderDate, finishing, modalInPresentation, isBeingDismissed, dismissed;
@property NSUInteger layouts, updates;
@property(copy) void (^save)(NSDictionary *);
@property(copy) void (^dismissal)(void);
- (void)selectStatus:(UIButton *)sender;
- (void)dateEnabledChanged;
- (void)saveBusiness;
- (void)close;
- (void)updateStatusButtons;
- (void)requestSheetLayout;
- (void)scrollToView:(id)view animated:(BOOL)animated;
- (void)dismissViewControllerAnimated:(BOOL)animated completion:(void (^)(void))completion;
- (void)finishDismissal;
@end
@implementation Editor
- (void)updateStatusButtons { self.updates++; }
- (void)requestSheetLayout { self.layouts++; }
- (void)scrollToView:(id)view animated:(BOOL)animated { (void)view; (void)animated; }
- (void)dismissViewControllerAnimated:(BOOL)animated completion:(void (^)(void))completion { (void)animated; self.dismissed=YES; self.dismissal=completion; }
- (void)finishDismissal { void (^done)(void)=self.dismissal; self.dismissal=nil; if(done)done(); }
'''
prefix = prefix.replace("#include <assert.h>", "#include <assert.h>\n" + bounds + "\n" + method(editor, "static NSArray<NSString *> *EditableBusinessStatuses("))
source = prefix + "\n".join(method(editor, signature) for signature in [
    "- (void)selectStatus:", "- (void)dateEnabledChanged", "- (void)saveBusiness"
]) + method(sheet[sheet.rindex("- (void)close {"):], "- (void)close {") + r'''
@end
static Editor *Fixture(void) {
    Editor *editor=[Editor new]; editor.businessStatus=@"unset";
    for(NSString *key in @[@"hasOrderDate",@"orderDate",@"noteField",@"errorLabel",@"saveButton",@"view"])
        [editor setValue:[Control new] forKey:key];
    editor.noteField.text=@"Business note"; editor.saveButton.enabled=YES; editor.errorLabel.hidden=YES; editor.orderDate.date=[NSDate dateWithTimeIntervalSince1970:1700000000];
    return editor;
}
static void Select(Editor *editor, NSString *status) {
    Control *sender=[Control new]; sender.tag=[EditableBusinessStatuses() indexOfObject:status]; [editor selectStatus:sender];
}
static NSDate *Date(NSString *value) {
    return [[NSISO8601DateFormatter new] dateFromString:value];
}
int main(void) { @autoreleasepool {
    NSCalendar *calendar=[[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian]; calendar.timeZone=[NSTimeZone timeZoneForSecondsFromGMT:0];
    NSDictionary *beforeMidnight=SHDWBackupOrderDateBounds(@"today",Date(@"2026-12-04T23:59:00Z"),calendar);
    NSDictionary *afterMidnight=SHDWBackupOrderDateBounds(@"today",Date(@"2026-12-05T00:01:00Z"),calendar);
    assert([beforeMidnight[@"orderedTo"] isEqual:afterMidnight[@"orderedFrom"]] && ![beforeMidnight[@"orderedFrom"] isEqual:afterMidnight[@"orderedFrom"]]);
    calendar.timeZone=[NSTimeZone timeZoneWithName:@"Europe/London"];
    NSDictionary *london=SHDWBackupOrderDateBounds(@"today",Date(@"2026-06-15T01:00:00Z"),calendar);
    assert([london[@"orderedFrom"] doubleValue]==Date(@"2026-06-14T23:00:00Z").timeIntervalSince1970);
    calendar.timeZone=[NSTimeZone timeZoneWithName:@"America/Los_Angeles"];
    NSDictionary *pacific=SHDWBackupOrderDateBounds(@"today",Date(@"2026-06-15T01:00:00Z"),calendar);
    assert([pacific[@"orderedFrom"] doubleValue]==Date(@"2026-06-14T07:00:00Z").timeIntervalSince1970);
    calendar.timeZone=[NSTimeZone timeZoneWithName:@"Europe/London"];
    NSDictionary *springDay=SHDWBackupOrderDateBounds(@"today",Date(@"2026-03-29T12:00:00Z"),calendar);
    NSDictionary *springWeek=SHDWBackupOrderDateBounds(@"week",Date(@"2026-03-29T12:00:00Z"),calendar);
    assert([springDay[@"orderedTo"] doubleValue]-[springDay[@"orderedFrom"] doubleValue]==23*3600);
    assert([springWeek[@"orderedTo"] doubleValue]-[springWeek[@"orderedFrom"] doubleValue]==167*3600);
    assert(!SHDWBackupOrderDateBounds(@"all",NSDate.date,calendar).count);
    Editor *editor=Fixture(); NSTimeInterval start=NSDate.date.timeIntervalSince1970;
    assert(![EditableBusinessStatuses() containsObject:@"unset"] && [EditableBusinessStatuses() indexOfObject:@"printed"] == [EditableBusinessStatuses() indexOfObject:@"ordered"] + 1);
    assert([EditableBusinessStatuses() indexOfObject:@"item_verification"] + 1 == [EditableBusinessStatuses() indexOfObject:@"dead"]);
    Select(editor,@"ordered");
    assert([editor.businessStatus isEqual:@"ordered"] && editor.hasOrderDate.on && !editor.orderDate.hidden && editor.suggestedOrderDate);
    assert(editor.orderDate.date.timeIntervalSince1970>=start && editor.orderDate.date.timeIntervalSince1970<=NSDate.date.timeIntervalSince1970);
    NSDate *first=editor.orderDate.date; Select(editor,@"ordered"); assert([editor.businessStatus isEqual:@"unset"] && editor.orderDate.date==first);
    for(NSString *status in @[@"printed",@"shipped",@"awaiting_inspection",@"withdrawing",@"completed",@"item_verification",@"dead"]){
        Select(editor,status); assert(editor.hasOrderDate.on && editor.orderDate.date==first);
    }
    editor.hasOrderDate.on=NO; [editor dateEnabledChanged]; assert(editor.orderDate.hidden);
    Select(editor,@"ordered"); assert(!editor.hasOrderDate.on && editor.orderDate.hidden);
    __block NSDictionary *saved=nil; __block NSUInteger callbacks=0;
    editor.noteField.text=@"Separate business note"; editor.save=^(NSDictionary *business){saved=business;callbacks++;};
    [editor saveBusiness]; assert(editor.finishing && editor.dismissed && !editor.saveButton.enabled && callbacks==0); [editor finishDismissal];
    assert(callbacks==1 && [saved[@"businessStatus"] isEqual:@"ordered"] && [saved[@"businessNote"] isEqual:@"Separate business note"] && !saved[@"orderedAt"] && !saved[@"note"]);
    [editor saveBusiness]; [editor finishDismissal]; assert(callbacks==1);
    editor=Fixture(); editor.hasOrderDate.on=YES; NSDate *backfilled=[NSDate dateWithTimeIntervalSince1970:1600000000]; editor.orderDate.date=backfilled; Select(editor,@"dead");
    editor.save=^(NSDictionary *business){saved=business;callbacks++;}; [editor saveBusiness]; [editor finishDismissal];
    assert(callbacks==2 && [saved[@"orderedAt"] isEqual:@1600000000] && [saved[@"businessStatus"] isEqual:@"dead"]);
    editor=Fixture(); editor.noteField.text=[@"x" stringByPaddingToLength:1001 withString:@"x" startingAtIndex:0]; editor.save=^(NSDictionary *business){(void)business;callbacks++;};
    [editor saveBusiness]; assert(!editor.finishing && !editor.dismissed && !editor.errorLabel.hidden && callbacks==2);
    editor=Fixture(); editor.hasOrderDate.on=YES; editor.orderDate.date=[NSDate dateWithTimeIntervalSince1970:0]; [editor saveBusiness]; assert(!editor.finishing && !editor.dismissed && !editor.errorLabel.hidden);
    editor=Fixture(); editor.save=^(NSDictionary *business){(void)business;callbacks++;}; [editor close]; [editor finishDismissal]; assert(editor.dismissed && callbacks==2);
    editor=Fixture(); busy=YES; [editor saveBusiness]; assert(!editor.finishing && !editor.dismissed); busy=NO;
    puts("backup business editor: first order date, preserved/backfilled/cleared dates, independent note, validation, cancel and operation gates passed");
} return 0; }
'''
with tempfile.TemporaryDirectory(prefix="shadow-backup-business-") as temporary:
    source_path = Path(temporary) / "main.m"
    binary = Path(temporary) / "check"
    source_path.write_text(source)
    subprocess.run(["xcrun", "clang", "-fobjc-arc", "-fblocks", "-Wall", "-Wextra", "-Werror", "-fsanitize=address,undefined",
                    "-framework", "Foundation", "-I" + str(root / "sdk/AppState"), str(source_path), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
