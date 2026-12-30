#!/usr/bin/env python3
"""Execute Manager pagination methods with Foundation service/view doubles.

This checks controller state and interaction gates, not UIKit rendering.
"""
from pathlib import Path
import os
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "src/Shadow.app/Screens/Backup/BackupViewController.m"


def method(source, signature):
    start = source.index(signature)
    end = source.index("\n@end", start)
    next_method = source.find("\n- (", start + len(signature), end)
    if next_method != -1:
        end = next_method
    return source[start:end]


PRELUDE = r'''
#import <Foundation/Foundation.h>
#import "SHDWAppStateCatalogQuery.h"
#import "Services/BackupPolicy.h"
#import "Services/RegionPresentation.h"
#include <stdio.h>
#include <stdlib.h>
enum { UIControlStateNormal, UIAccessibilityAnnouncementNotification };
enum { UIAccessibilityTraitButton=1, UIAccessibilityTraitSelected=2 };
static void UIAccessibilityPostNotification(int value, id message) { (void)value; (void)message; }
static NSString *SHDWText(NSString *value) { return value; }
static NSString *SHDWBackupBusinessStatusTitle(NSString *value) { return value; }
static id __attribute__((unused)) SHDWRegionFilterSymbol(NSString *region) { return [@"region-filter-" stringByAppendingString:region ?: @"none"]; }
static id __attribute__((unused)) SHDWSymbol(NSString *name, CGFloat size) { (void)size; return name; }
static id SHDWAccent(void) { return @"accent"; }
static NSString *CanonicalIDFV(NSString *value) { return value.length ? value : nil; }
static NSString *ProgressTitle(NSDictionary *event) { return event[@"stage"]; }
typedef struct { CGFloat top, left, bottom, right; } UIEdgeInsets;
@interface UIColor : NSObject
+ (id)systemRedColor;
+ (id)secondaryLabelColor;
@end
@implementation UIColor
+ (id)systemRedColor { return @"red"; }
+ (id)secondaryLabelColor { return @"secondary"; }
@end
enum { UIMenuElementStateOff, UIMenuElementStateOn };
@interface UIAction : NSObject
@property NSInteger state;
@property(copy) void (^handler)(UIAction *);
+ (instancetype)actionWithTitle:(NSString *)title image:(id)image identifier:(id)identifier handler:(void (^)(UIAction *))handler;
@end
@implementation UIAction
+ (instancetype)actionWithTitle:(NSString *)title image:(id)image identifier:(id)identifier handler:(void (^)(UIAction *))handler {
    (void)title; (void)image; (void)identifier;
    UIAction *action=[self new]; action.handler=handler; return action;
}
@end
@interface UIMenu : NSObject
@property(copy) NSArray *children;
+ (instancetype)menuWithTitle:(NSString *)title children:(NSArray *)children;
@end
@implementation UIMenu
+ (instancetype)menuWithTitle:(NSString *)title children:(NSArray *)children {
    (void)title;
    UIMenu *menu=[self new]; menu.children=children; return menu;
}
@end
@implementation NSIndexPath (TableRows)
- (NSInteger)row { return [self indexAtPosition:1]; }
+ (instancetype)indexPathForRow:(NSUInteger)row inSection:(NSUInteger)section {
    NSUInteger indexes[] = {section, row};
    return [self indexPathWithIndexes:indexes length:2];
}
@end
enum { UITableViewRowAnimationNone };
#define UIButton UIView
#define UITableViewCell UIView
#define SHDWBackupListCell UIView
@interface UIView : NSObject
@property(copy) NSArray *visibleCells;
@property(strong) UIView *businessButton, *actionsButton;
@property(copy) NSDictionary *snapshot;
@property(strong) NSIndexPath *cellPath;
@property(strong) UIView *leftBarButtonItem, *customView;
@property NSUInteger accessibilityTraits;
@property BOOL enabled, hidden, userInteractionEnabled, dragging, decelerating, animating, on;
@property double constant, alpha;
@property BOOL showingWorking;
@property NSUInteger tableReloads;
@property CGPoint contentOffset;
@property CGRect bounds;
@property CGSize contentSize;
@property UIEdgeInsets adjustedContentInset;
@property(copy) NSString *text, *bundleIdentifier, *accessibilityLabel, *accessibilityValue, *title;
@property(strong) id textColor, tableFooterView, image, tintColor;
@property(strong) UIMenu *menu;
@property(strong) UIView *symbol;
- (void)setImage:(id)image forState:(NSInteger)state;
- (void)setWorking:(BOOL)value;
- (void)setTitle:(NSString *)title forState:(NSInteger)state;
- (void)reloadData;
- (void)setContentOffset:(CGPoint)point animated:(BOOL)animated;
- (void)startAnimating;
- (void)stopAnimating;
@end
@implementation UIView
- (NSIndexPath *)indexPathForCell:(UIView *)cell { return cell.cellPath; }
+ (void)performWithoutAnimation:(dispatch_block_t)block { block(); }
- (void)insertRowsAtIndexPaths:(NSArray *)paths withRowAnimation:(NSInteger)animation {
    NSCAssert(paths.count && animation == UITableViewRowAnimationNone, @"expected nonanimated insert");
}
- (void)setImage:(id)image forState:(NSInteger)state { (void)state; self.image=image; }
- (void)setWorking:(BOOL)value { self.showingWorking=value; }
- (void)setTitle:(NSString *)title forState:(NSInteger)state { (void)state; self.text=title; }
- (void)reloadData { self.tableReloads++; }
- (void)setContentOffset:(CGPoint)point animated:(BOOL)animated { self.contentOffset=point; (void)animated; }
- (void)startAnimating { self.animating=YES; }
- (void)stopAnimating { self.animating=NO; }
@end
#define UIScrollView UIView
@interface SHDWOperationCoordinator : NSObject
+ (BOOL)isRunning;
@end
@implementation SHDWOperationCoordinator
+ (BOOL)isRunning { return NO; }
@end
@interface Service : NSObject
@property(copy) void (^pageCompletion)(NSDictionary *, NSError *);
@property(copy) void (^operationCompletion)(id, NSError *);
@property(copy) void (^operationProgress)(NSDictionary *);
@property NSUInteger offset, requests, stateRequests, writes;
@property(copy) NSString *selectedID;
- (void)loadEnvironmentForIDFV:(NSString *)idfv completion:(void (^)(NSDictionary *, NSError *))completion;
@property(copy) NSString *search, *region, *businessStatus, *bundleIdentifier;
@property(strong) NSNumber *orderedFrom, *orderedTo;
@property BOOL byOrder;
@property BOOL refresh, ascending;
@property BOOL running;
- (void)loadCatalogForSearch:(NSString *)search region:(NSString *)region businessStatus:(NSString *)status orderedFrom:(NSNumber *)from orderedTo:(NSNumber *)to sortByOrderDate:(BOOL)byOrder offset:(NSUInteger)offset refresh:(BOOL)refresh ascending:(BOOL)ascending completion:(void (^)(NSDictionary *, NSError *))completion;
- (void)performAction:(NSString *)action request:(NSDictionary *)request progress:(void (^)(NSDictionary *))progress completion:(void (^)(id, NSError *))completion;
- (void)finishPage:(NSDictionary *)page error:(NSError *)error;
@end
@implementation Service
- (void)loadEnvironmentForIDFV:(NSString *)idfv completion:(void (^)(NSDictionary *, NSError *))completion {
    NSCAssert(!self.pageCompletion, @"overlapping requests");
    self.selectedID=idfv; self.stateRequests++; self.pageCompletion=completion;
}
- (void)loadCatalogForSearch:(NSString *)search region:(NSString *)region businessStatus:(NSString *)status orderedFrom:(NSNumber *)from orderedTo:(NSNumber *)to sortByOrderDate:(BOOL)byOrder offset:(NSUInteger)offset refresh:(BOOL)refresh ascending:(BOOL)ascending completion:(void (^)(NSDictionary *, NSError *))completion {
    NSCAssert(!self.pageCompletion, @"overlapping requests");
    self.businessStatus=status; self.orderedFrom=from; self.orderedTo=to; self.byOrder=byOrder;
    self.ascending=ascending; self.region=region; self.search=search; self.offset=offset; self.refresh=refresh; self.requests++; self.pageCompletion=completion;
}
- (void)performAction:(NSString *)action request:(NSDictionary *)request progress:(void (^)(NSDictionary *))progress completion:(void (^)(id, NSError *))completion {
    (void)action; (void)request; self.writes++; self.operationProgress=progress; self.operationCompletion=completion;
}
- (void)finishPage:(NSDictionary *)page error:(NSError *)error {
    void (^completion)(NSDictionary *, NSError *)=self.pageCompletion;
    NSCAssert(completion, @"missing request"); self.pageCompletion=nil; completion(page,error);
}
@end
@interface Controller : NSObject
@property(strong) UIView *navigationItem;
@property(strong) Service *service;
@property(strong) UIView *regionButton, *searchField, *status, *table, *tableHeight, *selector, *action, *pagingSpinner, *listBackground, *listSpinner, *selected, *emptyIcon, *sortButton, *businessFilterButton;
@property(nonatomic,copy) NSArray *catalog;
@property(copy) NSDictionary *currentBackup, *recoverySnapshot;
@property(copy) NSString *liveIDFV, *regionFilter, *businessFilter, *orderDateFilter;
@property(strong) NSNumber *orderedFrom, *orderedTo;
@property BOOL sortByOrderDate, onlyWithBusinessStatus;
@property BOOL loading, loadingMore, working, queryPending, catalogFailed, reloadPending, restorePending, hasMore, catalogErrorVisible, dateAscending;
@property NSUInteger loadGeneration, nextOffset;
@property BOOL pageVisible;
@property NSUInteger applicationReloads, repairOffers;
- (void)loadCatalog;
- (void)toggleDateOrder;
- (void)toggleBusinessStatusFilter;
- (void)updateBusinessFilterMenu;
- (void)toggleRegion;
- (void)loadMore;
- (void)loadMoreIfNeeded;
- (void)scrollViewDidScroll:(UIScrollView *)scrollView;
- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView;
- (void)requestPage:(BOOL)append repair:(BOOL)repair;
- (void)updateRelativeOrderDateFilter;
- (void)updateControls;
- (NSDictionary *)snapshotForButton:(UIButton *)sender;
- (void)reloadApplications;
- (void)collapseSelector;
- (void)perform:(NSString *)action request:(NSDictionary *)request;
@end
@implementation Controller
- (void)reloadApplications { self.applicationReloads++; self.reloadPending=NO; [self loadCatalog]; }
- (void)collapseSelector {}
- (void)offerIndexRepair { self.repairOffers++; }
'''

RESTORE = r'''
@end
@interface RestoreController : NSObject
@property(strong) Service *service;
@property(copy) void (^completion)(void);
@property(copy) NSString *sheetTitle;
@property(strong) UIView *snapshotName, *snapshotDate;
@property(copy) NSString *expectedCurrentIDFV, *selectedIDFV;
@property(strong) NSError *operationError;
@property NSUInteger stateGeneration;
@property BOOL dismissed, retryStateCheck, sameIDFV, requiresRecovery, requiresCurrentBackup, savePreference, completed;
@property BOOL modalInPresentation;
@property(strong) UIView *action, *saveCurrent, *status, *saveRow, *hint, *closeButton;
@property(weak) RestoreController *presentingViewController, *presentedViewController;
@property(copy) NSDictionary *snapshot;
- (BOOL)isBeingDismissed;
- (void)restore;
- (void)refreshRecoveryState;
- (void)updateTitle;
- (void)requestSheetLayout;
- (void)notifyCompletion;
- (void)close;
- (void)dismissViewControllerAnimated:(BOOL)animated completion:(void (^)(void))completion;
@end
static NSString *SHDWBackupDate(id value) { return [value description]; }
static dispatch_block_t restoreDismissal;
static void ScheduleRestoreDismissal(dispatch_time_t time, dispatch_queue_t queue, dispatch_block_t block) {
    (void)time; (void)queue; restoreDismissal = [block copy];
}
#define dispatch_after ScheduleRestoreDismissal
@implementation RestoreController
- (BOOL)isBeingDismissed { return self.dismissed; }
- (void)updateTitle {}
- (void)requestSheetLayout {}
- (void)dismissViewControllerAnimated:(BOOL)animated completion:(void (^)(void))completion {
    (void)animated; (void)completion; self.dismissed=YES;
}
'''

SCENARIOS = r'''
@end
static NSUInteger failures;
static void Check(BOOL value, NSString *message) {
    if (!value) { fprintf(stderr,"FAIL: %s\n",message.UTF8String); failures++; }
}
static NSDictionary *Page(NSArray *items, NSUInteger next, BOOL more) {
    return @{@"items":items,@"total":@2,@"nextOffset":@(next),@"hasMore":@(more),@"currentIDFV":@"active",@"currentSnapshot":@{@"idfv":@"active"},@"restorePending":@NO};
}
static Controller *Fixture(void) {
    Controller *c=[Controller new]; c.service=[Service new];
    for(NSString *key in @[@"searchField",@"status",@"table",@"tableHeight",@"selector",@"action",@"pagingSpinner",@"listBackground",@"listSpinner",@"selected",@"emptyIcon",@"sortButton",@"businessFilterButton"])
        [c setValue:[UIView new] forKey:key];
    c.sortButton.image=@"clock";
    c.searchField.text=@""; c.liveIDFV=@"active"; c.selected.bundleIdentifier=@"fixture.app"; c.pageVisible=YES;
    c.table.bounds=CGRectMake(0,0,320,400); c.table.contentSize=CGSizeMake(320,1000);
    c.table.adjustedContentInset=(UIEdgeInsets){0,0,20,0};
    return c;
}
int main(void) { @autoreleasepool {
    RestoreController *restore=[RestoreController new]; restore.service=[Service new];
    __block NSUInteger refreshes=0;
    restore.completion=^{refreshes++;}; restore.service.running=YES; [restore close];
    Check(!restore.dismissed && refreshes==0,@"running restore cannot close or refresh");
    restore.service.running=NO; [restore close];
    Check(restore.dismissed && refreshes==1,@"restore close refreshes without waiting for animation completion");
    [restore close]; Check(refreshes==1,@"restore close refreshes only once");
    for (int manual=0; manual<=1; manual++) {
        refreshes=0;
        RestoreController *restored=[RestoreController new], *presenter=[RestoreController new];
        restored.service=[Service new]; restored.action=[UIView new]; restored.action.symbol=[UIView new];
        restored.closeButton=[UIView new]; restored.hint=[UIView new]; restored.status=[UIView new];
        restored.action.enabled=YES; restored.saveRow=[UIView new]; restored.snapshot=@{@"idfv":@"saved"}; restored.completion=^{refreshes++;};
        restored.presentingViewController=presenter; presenter.presentedViewController=restored;
        [restored restore];
        if (manual) {
            NSError *failure=[NSError errorWithDomain:@"fixture" code:1 userInfo:nil];
            restored.service.operationCompletion(nil,failure);
            Check(!refreshes && !restoreDismissal && !restored.dismissed,@"failed restore stays open without refreshing the list");
            [restored.service finishPage:@{@"selectedSnapshot":restored.snapshot, @"currentIDFV":@"active", @"currentSnapshot":@{}, @"restorePending":@NO} error:nil];
            Check(restored.action.enabled,@"failed restore can retry");
            [restored restore];
        }
        void (^finishRestore)(id,NSError *)=restored.service.operationCompletion;
        restored.service.operationCompletion=nil; finishRestore(@{},nil);
        Check(!restored.dismissed && refreshes==1 && [restored.action.text isEqual:@"Restore completed"] &&
              [restored.action.symbol.image isEqual:@"checkmark.circle"] && restored.hint.hidden,
              @"success immediately refreshes once while showing completion");
        Check(restoreDismissal!=nil,@"successful restore schedules dismissal");
        restored.service.running=YES; // The completed sheet shares a service with the refreshing list.
        if (manual) {
            [restored close];
            Check(restored.dismissed && refreshes==1,@"manual close does not refresh again");
        }
        if(restoreDismissal) restoreDismissal();
        Check(restored.dismissed && refreshes==1,@"timer never repeats the success refresh");
        restoreDismissal=nil;
    }
    Controller *c=Fixture(); Service *s=c.service;
    NSDictionary *first=@{@"idfv":@"one"}, *second=@{@"idfv":@"two"};
    NSError *error=[NSError errorWithDomain:@"fixture" code:1 userInfo:@{NSLocalizedDescriptionKey:@"Temporary query failure"}];
    [c loadCatalog];
    Check(c.loading && s.offset==0 && !s.refresh,@"ordinary first page ran a database integrity check");
    Check(!c.action.showingWorking,@"catalog refresh must not animate the backup action");
    c.working=YES; [c updateControls];
    Check(c.action.showingWorking,@"actual operation must animate the backup action");
    c.working=NO; [c updateControls];
    [s finishPage:Page(@[first],1,YES) error:nil];
    Check([c.catalog isEqual:@[first]] && c.hasMore && c.table.userInteractionEnabled && !c.pagingSpinner.animating,@"first page allows scrolling with idle spinner");
    NSUInteger requests=s.requests;
    // Non-table scrolling and programmatic table movement never fetch pages.
    UIView *other=[UIView new]; other.dragging=YES;
    [c scrollViewDidScroll:other]; [c scrollViewWillBeginDragging:other];
    c.table.contentOffset=CGPointMake(0,600); [c scrollViewDidScroll:c.table];
    Check(s.requests==requests,@"non-table and programmatic scrolling do not load");
    c.table.dragging=YES; c.table.contentOffset=CGPointMake(0,499);
    [c scrollViewDidScroll:c.table];
    Check(s.requests==requests,@"121 points from adjusted bottom does not load");
    c.queryPending=YES; c.table.contentOffset=CGPointMake(0,500);
    [c scrollViewDidScroll:c.table];
    Check(s.requests==requests,@"pending new search prevents appending an old page");
    c.queryPending=NO; [c scrollViewDidScroll:c.table];
    Check(s.requests==requests+1 && s.offset==1 && !s.refresh,@"within 120 points triggers one append at returned cursor");
    Check(c.loadingMore && c.loading && c.pagingSpinner.animating && c.table.userInteractionEnabled,@"append displays spinner and leaves table scrollable");
    [c scrollViewDidScroll:c.table]; [c scrollViewWillBeginDragging:c.table];
    Check(s.requests==requests+1,@"concurrent scroll callbacks cannot duplicate an in-flight request");
    [s finishPage:nil error:error];
    Check([c.catalog isEqual:@[first]] && c.hasMore && c.nextOffset==1,@"append failure retains current items and cursor");
    Check(c.table.userInteractionEnabled && !c.loadingMore && !c.pagingSpinner.animating,@"append failure leaves table scrollable and stops spinner");
    Check([c.status.text isEqual:error.localizedDescription] && [c.status.textColor isEqual:UIColor.systemRedColor],@"append error is displayed");
    [c scrollViewDidScroll:c.table]; c.table.dragging=NO; c.table.decelerating=YES;
    [c scrollViewDidScroll:c.table];
    Check(s.requests==requests+1,@"failed request cannot loop on the same drag/deceleration");
    c.table.decelerating=NO; c.table.dragging=YES;
    [c scrollViewWillBeginDragging:c.table];
    Check(s.requests==requests+2 && s.offset==1 && c.loadingMore,@"new drag retries the failed page at the same cursor");
    [s finishPage:Page(@[second],2,NO) error:nil];
    Check([c.catalog isEqual:@[first,second]] && !c.hasMore && !c.catalogFailed,@"retry appends once and finishes pagination");
    Check(!c.loadingMore && !c.pagingSpinner.animating,@"successful append stops spinner");
    Check(!c.status.text.length && ![c.status.textColor isEqual:UIColor.systemRedColor],@"successful retry clears previous query error and red color");
    [c scrollViewDidScroll:c.table]; [c scrollViewWillBeginDragging:c.table];
    Check(s.requests==requests+2,@"exhausted pages never request another append");
    // First-page errors recover as well, independently of append handling.
    [c loadCatalog]; [s finishPage:nil error:error];
    Check(c.catalogFailed && !c.table.userInteractionEnabled,@"first page failure disables unauthoritative results");
    c.searchField.text=@"new search"; [c loadCatalog];
    [s finishPage:Page(@[first],1,NO) error:nil];
    Check([s.search isEqual:@"new search"] && !c.catalogFailed && !c.status.text.length && ![c.status.textColor isEqual:UIColor.systemRedColor],@"new successful search clears first-page query error");
    [c loadCatalog];
    NSMutableDictionary *pending = [Page(@[],0,NO) mutableCopy];
    pending[@"restorePending"] = @YES;
    pending[@"recoverySnapshot"] = @{@"idfv":@"active",@"owner":@"phone",@"restorePending":@YES,
        @"recoverySource":@YES,@"resetPending":@YES};
    [s finishPage:pending error:nil];
    Check(!c.catalog.count && c.action.enabled && [c.action.text isEqual:@"Retry restore"],
          @"filters hid the primary reset recovery action");
    // Toggle starts a fresh query, preserving search and carrying order to paging.
    c.searchField.text=@"sort search"; [c toggleDateOrder];
    Check(c.dateAscending && s.ascending && s.offset==0 && [s.search isEqual:@"sort search"] && [c.sortButton.image isEqual:@"clock"] && [c.sortButton.tintColor isEqual:UIColor.secondaryLabelColor],@"ascending toggle queries first page with current search");
    [c toggleDateOrder]; Check(c.dateAscending,@"in-flight query blocks another toggle");
    [s finishPage:Page(@[first],1,YES) error:nil]; [c loadMore];
    Check(s.ascending && s.offset==1,@"pagination retains ascending order");
    [s finishPage:Page(@[second],2,NO) error:nil]; [c toggleDateOrder];
    Check(!c.dateAscending && !s.ascending && s.offset==0 && [c.sortButton.image isEqual:@"clock"] && [c.sortButton.tintColor isEqual:SHDWAccent()],@"second toggle returns to descending first page");
    [s finishPage:Page(@[second],1,NO) error:nil];
    // Region filtering cycles directly like sorting, preserves search/order and resets paging.
    c.regionButton=[UIView new];
    for (NSString *code in @[@"FR",@"GB",@"US",@""]) {
        [c toggleRegion];
        Check([(c.regionFilter ?: @"") isEqual:code] && [(s.region ?: @"") isEqual:code],@"region cycle reaches the service");
        Check(s.offset==0 && [s.search isEqual:@"sort search"] && !s.ascending,@"region change resets page while preserving search and order");
        Check(!c.regionButton.enabled,@"region button disabled during query");
        Check([c.regionButton.image isEqual:SHDWRegionFilterSymbol(code.length ? code : nil)] && !c.regionButton.title,@"region selection always uses an image without switching to a title");
        NSString *selected=c.regionFilter; [c toggleRegion];
        Check(c.regionFilter==selected,@"in-flight request blocks region change");
        [s finishPage:Page(@[first],1,YES) error:nil]; [c loadMore];
        Check(s.offset==1 && [(s.region ?: @"") isEqual:code],@"pagination retains selected region");
        [s finishPage:Page(@[second],2,NO) error:nil];
    }
    c.working=YES; NSUInteger beforeRegionRequests=s.requests; [c toggleRegion];
    Check(!c.regionFilter && s.requests==beforeRegionRequests,@"backup operation blocks region change"); c.working=NO;
    for (NSString *region in @[@"",@"FR",@"GB",@"US"]) {
        if (![(c.regionFilter ?: @"") isEqual:region]) { [c toggleRegion]; [s finishPage:Page(@[],0,NO) error:nil]; }
        for (NSString *search in @[@"",@"combined search"]) {
            c.searchField.text=search;
            for (NSNumber *ascending in @[@NO,@YES]) {
                if (c.dateAscending!=ascending.boolValue) [c toggleDateOrder]; else [c loadCatalog];
                Check([(s.region ?: @"") isEqual:region] && [s.search isEqual:search] && s.ascending==ascending.boolValue && s.offset==0,@"combined first page retains region, search and order");
                [s finishPage:Page(@[first],1,YES) error:nil]; [c loadMore];
                Check([(s.region ?: @"") isEqual:region] && [s.search isEqual:search] && s.ascending==ascending.boolValue && s.offset==1,@"combined next page retains all three conditions");
                [s finishPage:Page(@[second],2,NO) error:nil];
            }
        }
    }
    [c loadCatalog]; c.searchField.text=@"new search during region query"; c.queryPending=YES;
    [s finishPage:Page(@[first],1,YES) error:nil];
    Check([s.region isEqual:@"US"] && s.ascending && [s.search isEqual:c.searchField.text] && s.offset==0,@"pending search restarts with current region and order instead of accepting stale results");
    [s finishPage:Page(@[],0,NO) error:nil];
    [c toggleRegion]; [s finishPage:Page(@[first],1,NO) error:nil];
    Check(!s.region && [s.search isEqual:c.searchField.text] && s.ascending,@"clearing country preserves search and sort");
    // Business filters and order-date sorting travel together across pages.
    c.businessFilter=@"ordered"; c.orderedFrom=@1700000000; c.orderedTo=@1800000000; c.sortByOrderDate=YES;
    [c loadCatalog];
    Check([s.businessStatus isEqual:@"ordered"] && [s.orderedFrom isEqual:c.orderedFrom] && [s.orderedTo isEqual:c.orderedTo] && s.byOrder && s.offset==0,@"first page carries status, dates and order-date sort");
    Check(!c.businessFilterButton.enabled,@"business filter is disabled while loading");
    [s finishPage:Page(@[first],1,YES) error:nil]; [c loadMore];
    Check([s.businessStatus isEqual:@"ordered"] && [s.orderedFrom isEqual:@1700000000] && [s.orderedTo isEqual:@1800000000] && s.byOrder && s.offset==1,@"next page retains business filters");
    c.businessFilter=@"dead"; c.orderedFrom=@1750000000;
    [s finishPage:Page(@[second],2,NO) error:nil];
    Check(s.offset==0 && [s.businessStatus isEqual:@"dead"] && [s.orderedFrom isEqual:@1750000000] && [c.catalog isEqual:@[first]],@"changed business filter rejects a stale append and restarts at page zero");
    [s finishPage:Page(@[second],1,NO) error:nil];
    Check([c.catalog isEqual:@[second]] && c.businessFilterButton.enabled,@"new business query replaces stale results");
    [c toggleBusinessStatusFilter];
    Check([s.businessStatus isEqual:SHDWAppStateCatalogBusinessStatusSet] && s.offset==0 &&
          [s.orderedFrom isEqual:@1750000000] && s.byOrder && [s.search isEqual:c.searchField.text],
          @"quick filter replaces exact status and keeps the other filters");
    Check([c.businessFilterButton.image hasSuffix:@".fill"] && [c.businessFilterButton.tintColor isEqual:SHDWAccent()],
          @"active quick filter uses the filled accent icon");
    Check(c.businessFilterButton.accessibilityTraits & UIAccessibilityTraitSelected,@"active shortcut exposes native selected state");
    [s finishPage:Page(@[first],1,YES) error:nil]; [c loadMore];
    Check([s.businessStatus isEqual:SHDWAppStateCatalogBusinessStatusSet] && s.offset==1,@"quick filter survives pagination");
    [s finishPage:Page(@[second],2,NO) error:nil];
    [c toggleBusinessStatusFilter];
    Check(![c.businessFilterButton.image hasSuffix:@".fill"] && [s.businessStatus isEqual:@"dead"],
          @"turning off the shortcut restores the previous exact status");
    [s finishPage:Page(@[second],1,NO) error:nil];
    [c toggleBusinessStatusFilter]; [s finishPage:Page(@[first],1,NO) error:nil];
    UIMenu *stateMenu=c.businessFilterButton.menu.children.firstObject;
    UIAction *allStatuses=stateMenu.children.firstObject;
    Check(allStatuses.state==UIMenuElementStateOff,@"all statuses is unchecked during shortcut");
    UIAction *orderedChoice=stateMenu.children[[SHDWAppStateBusinessStatuses() indexOfObject:@"ordered"]+1];
    orderedChoice.handler(orderedChoice);
    Check(!c.onlyWithBusinessStatus && [s.businessStatus isEqual:@"ordered"],@"selecting a menu status exits shortcut mode");
    [s finishPage:Page(@[second],1,NO) error:nil];
    c.businessFilter=nil; c.orderedFrom=nil; c.orderedTo=nil; c.sortByOrderDate=NO;
    [c updateBusinessFilterMenu];
    Check([c.businessFilterButton.tintColor isEqual:UIColor.secondaryLabelColor],@"inactive filter uses the existing gray tint");
    c.businessFilter=@"dead"; c.orderedFrom=@1750000000; c.orderedTo=@1800000000; c.sortByOrderDate=YES;
    [c loadCatalog]; c.orderedTo=@1790000000; c.sortByOrderDate=NO;
    [s finishPage:Page(@[first],1,NO) error:nil];
    Check(!s.byOrder && [s.orderedTo isEqual:@1790000000] && s.offset==0,@"changed upper bound and date field reject a stale first page");
    [s finishPage:Page(@[second],1,NO) error:nil];
    c.businessFilter=nil; c.orderedFrom=nil; c.orderedTo=nil;
    [c loadCatalog]; [s finishPage:Page(@[first],1,NO) error:nil];
    Check(!s.businessStatus && !s.orderedFrom && !s.orderedTo && !s.byOrder,@"clearing business filters leaves backup date sorting");
    c.orderDateFilter=@"today"; c.orderedFrom=@1; c.orderedTo=@2;
    [c loadCatalog];
    Check(![s.orderedFrom isEqual:@1] && ![s.orderedTo isEqual:@2] && s.orderedFrom.doubleValue<s.orderedTo.doubleValue,@"fresh query recomputes relative dates instead of reusing stale boundaries");
    NSNumber *dayStart=s.orderedFrom, *dayEnd=s.orderedTo;
    [s finishPage:Page(@[first],1,YES) error:nil]; [c loadMore];
    Check([s.orderedFrom isEqual:dayStart] && [s.orderedTo isEqual:dayEnd],@"appended page keeps the original query date window");
    [s finishPage:Page(@[second],2,NO) error:nil];
    c.orderDateFilter=@"all"; [c loadCatalog]; Check(!s.orderedFrom && !s.orderedTo,@"all dates clears relative bounds");
    [s finishPage:Page(@[first],1,NO) error:nil]; c.orderDateFilter=nil;
    // A restore can change identity after the controller sampled preferences.
    c.liveIDFV=@"previous";
    [c loadCatalog]; [s finishPage:Page(@[first],1,NO) error:nil];
    Check([c.liveIDFV isEqual:@"active"],@"refreshed current backup replaces the pre-restore identity");
    // A successful write replaces any query error; its message survives refresh.
    [c loadCatalog]; [s finishPage:nil error:error];
    [c perform:@"edit" request:@{}];
    Check(c.status.hidden && !c.status.text.length,@"operation starts without duplicate progress text");
    s.operationProgress(@{@"stage":@"Streaming backup"});
    Check([c.action.text isEqual:@"Streaming backup"] && c.status.hidden && !c.status.text.length,@"progress updates only the action button");
    void (^done)(id,NSError *)=s.operationCompletion; s.operationCompletion=nil; done(@{},nil);
    Check(c.status.hidden && !c.status.text.length,@"successful operation has no redundant text during refresh");
    [s finishPage:Page(@[first],1,NO) error:nil];
    Check(c.status.hidden && !c.status.text.length,@"successful refresh retains a clean operation area");
    [c perform:@"backup" request:@{}];
    done=s.operationCompletion; s.operationCompletion=nil; done(nil,error);
    Check(!c.status.hidden && [c.status.text isEqual:error.localizedDescription],@"operation failures remain visible");
    [s finishPage:Page(@[first],1,NO) error:nil];
    c.catalog=@[]; c.searchField.text=@"no match"; [c loadCatalog];
    Check(c.emptyIcon.hidden && c.listSpinner.animating,@"loading hides empty icon and uses spinner");
    [s finishPage:Page(@[],0,NO) error:nil];
    Check(!c.emptyIcon.hidden && !c.listBackground.hidden && !c.listSpinner.animating,@"empty search displays the empty icon");
    Check([c.emptyIcon.accessibilityLabel isEqual:@"No matching backups"],@"empty search keeps an accessibility description");
    c.searchField.text=@""; [c loadCatalog]; [s finishPage:Page(@[],0,NO) error:nil];
    Check(!c.emptyIcon.hidden && [c.emptyIcon.accessibilityLabel isEqual:@"No backups yet"],@"empty catalog displays the icon");
    c.onlyWithBusinessStatus=YES; [c updateControls];
    Check([c.emptyIcon.accessibilityLabel isEqual:@"No matching backups"],@"empty shortcut results are described as filtered");
    c.onlyWithBusinessStatus=NO; c.regionFilter=@"FR"; [c updateControls];
    Check([c.emptyIcon.accessibilityLabel isEqual:@"No matching backups"],@"empty region results are described as filtered");
    c.regionFilter=nil; c.orderedTo=@1800000000; [c updateControls];
    Check([c.emptyIcon.accessibilityLabel isEqual:@"No matching backups"],@"empty order-date results are described as filtered");
    c.orderedTo=nil; c.sortByOrderDate=YES; [c updateControls];
    Check([c.emptyIcon.accessibilityLabel isEqual:@"No backups yet"],@"sort order alone is not a filter");
    c.sortByOrderDate=NO;
    NSMutableDictionary *page = [Page(@[first],1,NO) mutableCopy];
    page[@"currentIDFV"] = @"unbacked";
    page[@"currentSnapshot"] = @{};
    [c loadCatalog]; [s finishPage:page error:nil];
    Check([c.liveIDFV isEqual:@"unbacked"] && !c.currentBackup,@"active identity is independent of a saved backup");
    page[@"currentIDFV"] = @"restored";
    [c loadCatalog]; [s finishPage:page error:nil];
    Check([c.liveIDFV isEqual:@"restored"],@"refresh directly applies the helper identity");
    page[@"currentIDFV"] = @"";
    [c loadCatalog]; [s finishPage:page error:nil];
    Check(!c.liveIDFV && !c.currentBackup && !c.action.enabled && c.table.userInteractionEnabled &&
          [c.catalog isEqual:@[first]],@"missing current ID must clear selection and keep saved rows accessible");
    RestoreController *retry = [RestoreController new];
    retry.service = [Service new]; retry.action = [UIView new]; retry.saveCurrent = [UIView new];
    retry.saveRow = [UIView new]; retry.hint = [UIView new]; retry.snapshotName = [UIView new];
    retry.status = [UIView new]; retry.snapshot = @{@"idfv":@"saved"};
    retry.savePreference = YES; retry.requiresRecovery = YES; retry.saveCurrent.on = NO;
    NSMutableDictionary *rechecked = [Page(@[],0,NO) mutableCopy];
    rechecked[@"currentSnapshot"] = @{};
    rechecked[@"selectedSnapshot"] = @{@"idfv":@"saved", @"title":@"Fresh title"};
    [retry refreshRecoveryState]; [retry.service finishPage:nil error:error];
    Check(retry.action.enabled && [retry.action.text isEqual:@"Check status"] && !retry.status.hidden,
          @"catalog failure stranded the restore sheet");
    [retry restore];
    Check(!retry.service.writes && !retry.service.requests && retry.service.stateRequests == 2 &&
          [retry.service.selectedID isEqual:@"saved"], @"retry of a status failure issued a write or a list request");
    [retry.service finishPage:rechecked error:nil];
    Check([retry.snapshotName.text isEqual:@"Fresh title"], @"off-page title stale after recheck");
    Check(!retry.requiresRecovery && retry.action.enabled && retry.saveCurrent.on,
          @"interrupted helper without a journal discarded the original save choice");
    retry.savePreference = NO;
    [retry refreshRecoveryState]; [retry.service finishPage:rechecked error:nil];
    Check(!retry.saveCurrent.on, @"refresh overrode an explicit discard choice");
    retry.operationError = [NSError errorWithDomain:@"fixture" code:2
                                          userInfo:@{@"outcomeUnknown":@YES, NSLocalizedDescriptionKey:@"write uncertain"}];
    [retry applyEnvironment:rechecked]; [retry restore];
    Check(!retry.action.enabled && !retry.service.writes, @"unknown outcome replayed a mutation");
    [retry refreshRecoveryState]; [retry.service finishPage:nil error:error];
    Check(retry.hint.hidden && [retry.status.text containsString:@"write uncertain"] &&
          [retry.status.text containsString:error.localizedDescription], @"status failure lost the original operation error");
    [retry restore]; [retry.service finishPage:rechecked error:nil];
    Check(!retry.status.hidden && [retry.status.text isEqual:@"write uncertain"] && !retry.action.enabled,
          @"successful status recheck hid an unknown write result");
    retry.operationError = nil;
    rechecked[@"selectedSnapshot"] = @{@"idfv":@"saved",@"owner":@"rv"};
    [retry applyEnvironment:rechecked]; [retry restore];
    Check(!retry.action.enabled && [retry.hint.text isEqual:@"Controlled by RV"] && !retry.service.writes,
          @"owner change left stale access");
    rechecked[@"selectedSnapshot"] = @{@"idfv":@"saved"};
    [retry applyEnvironment:rechecked];
    retry.saveCurrent.on = NO;
    [retry enteredForeground:nil];
    rechecked[@"currentIDFV"] = @"another";
    [retry.service finishPage:rechecked error:nil]; [retry restore];
    Check(!retry.action.enabled && retry.savePreference && !retry.service.writes && [retry.expectedCurrentIDFV isEqual:@"active"],
          @"discard decision was reused for a different current environment");
    rechecked[@"currentIDFV"] = @"active";
    rechecked[@"selectedSnapshot"] = @{};
    [retry applyEnvironment:rechecked]; [retry restore];
    Check(!retry.action.enabled && !retry.snapshot.count && !retry.service.writes &&
          [retry.hint.text isEqual:@"Backup unavailable"], @"deleted selection used old metadata");

    [c loadCatalog]; [s finishPage:Page(@[first],1,YES) error:nil];
    UIView *row=[UIView new]; c.table.visibleCells=@[row];
    [c loadMore];
    Check(!row.userInteractionEnabled && c.table.userInteractionEnabled, @"paging allowed row actions or blocked scrolling");
    [s finishPage:pending error:nil];
    Check(c.loading && !c.loadingMore && s.offset==0, @"same-ID pending transition appended stale rows");
    [s finishPage:pending error:nil];
    Check(c.restorePending && !c.catalog.count && row.userInteractionEnabled, @"replacement page left stale controls");
    Controller *same=Fixture(); Service *existing=same.service;
    NSDictionary *unchanged=Page(@[first],1,NO);
    [same loadCatalog]; [existing finishPage:unchanged error:nil];
    NSUInteger tableReloads=same.table.tableReloads;
    [same loadCatalog];
    Check(!same.table.userInteractionEnabled && same.catalog.count==1,@"same-app page reload should keep visible rows inactive");
    [existing finishPage:unchanged error:nil];
    Check(same.table.tableReloads==tableReloads && same.table.userInteractionEnabled,@"identical page caused a table rebuild");
    NSMutableDictionary *newActive=unchanged.mutableCopy; newActive[@"currentIDFV"]=@"one";
    [same loadCatalog]; [existing finishPage:newActive error:nil];
    Check(same.table.tableReloads==tableReloads+1,@"changed active row was not repainted");
    [same perform:@"edit" request:@{}]; same.reloadPending=YES;
    NSUInteger pages=existing.requests;
    existing.operationCompletion(@{},nil);
    Check(!same.reloadPending && same.applicationReloads==1 && existing.requests==pages+1 && !existing.refresh,
          @"edit with a deferred foreground reload did not coalesce its refresh");
    [existing finishPage:newActive error:nil];
    Check(existing.requests==pages+1 && !same.loading,@"edit issued two sequential page loads");
    same.pageVisible=NO; same.hasMore=YES;
    [same loadCatalog]; [same loadMore];
    Check(existing.requests==pages+1,@"hidden page performed list work");
    same.pageVisible=YES; [same loadCatalog];
    same.pageVisible=NO; same.queryPending=YES;
    [existing finishPage:unchanged error:nil];
    Check(existing.requests==pages+2 && !same.loading,@"hidden completion issued a new query");
    Controller *rowController=Fixture();
    row=[UIView new]; row.businessButton=[UIView new]; row.actionsButton=[UIView new];
    rowController.table.visibleCells=@[row]; row.cellPath=[NSIndexPath indexPathForRow:1 inSection:0];
    row.snapshot=@{@"idfv":@"B"}; rowController.catalog=@[@{@"idfv":@"A"},row.snapshot];
    Check([rowController snapshotForButton:row.businessButton]==row.snapshot &&
          [rowController snapshotForButton:row.actionsButton]==row.snapshot,@"visible buttons should target the configured snapshot");
    rowController.loading=YES;
    Check(![rowController snapshotForButton:row.businessButton],@"row action accepted during a refresh");
    rowController.loading=NO;
    row.cellPath=[NSIndexPath indexPathForRow:0 inSection:0];
    Check(![rowController snapshotForButton:row.actionsButton],@"stale row targeted another backup");
    row.snapshot=rowController.catalog[0];
    Check([rowController snapshotForButton:row.actionsButton]==row.snapshot,@"reused row retained previous action target");
    rowController.table.visibleCells=@[];
    Check(![rowController snapshotForButton:row.businessButton],@"offscreen button targeted an old backup");
    Controller *broken=Fixture(); Service *brokenService=broken.service;
    NSError *corrupt=[NSError errorWithDomain:@"fixture" code:1 userInfo:@{@"errorCode":@"index_corrupt"}];
    [broken loadCatalog]; [brokenService finishPage:nil error:error];
    Check(!broken.repairOffers,@"ordinary read failure offered a destructive rebuild");
    [broken loadCatalog]; [brokenService finishPage:nil error:corrupt];
    Check(broken.repairOffers==1 && !brokenService.refresh && !brokenService.pageCompletion && broken.catalogFailed,
          @"confirmed corruption must offer repair without automatically rebuilding");
    [broken requestPage:NO repair:YES];
    Check(brokenService.refresh && brokenService.offset==0,@"explicit recovery must verify and reload the first page");
    [brokenService finishPage:nil error:corrupt];
    Check(broken.repairOffers==1 && broken.catalogFailed,@"failed repair repeated the destructive offer");
    if(failures)return 1;
    puts("backup pagination: real scroll callbacks, bounded auto paging, spinner, retry, query recovery and operation messages passed");
} return 0; }
'''


def main():
    if sys.platform != "darwin":
        raise SystemExit("This optional check requires macOS Foundation")
    source = SOURCE.read_text()
    signatures = [
        "- (void)toggleDateOrder {", "- (void)toggleRegion {", "- (void)loadCatalog {", "- (void)loadMore {",
        "- (NSString *)effectiveBusinessFilter {", "- (void)toggleBusinessStatusFilter {", "- (void)updateBusinessFilterMenu {",
        "- (void)loadMoreIfNeeded {", "- (void)scrollViewDidScroll:",
        "- (void)scrollViewWillBeginDragging:",
        "- (void)updateRelativeOrderDateFilter", "- (void)requestPage:", "- (NSDictionary *)snapshotForButton:",
        "- (void)updateControls {", "- (void)perform:",
    ]
    presentation = (ROOT / "src/Shadow.app/Services/BackupPresentation.m").read_text()
    start = presentation.index("NSDictionary<NSString *, NSNumber *> *SHDWBackupOrderDateBounds(")
    end = presentation.index("{", start) + 1
    depth = 1
    while depth:
        depth += (presentation[end] == "{") - (presentation[end] == "}")
        end += 1
    bounds = presentation[start:end]
    prelude = PRELUDE.replace("#include <stdlib.h>", "#include <stdlib.h>\n" + bounds)
    code = (prelude + "\n".join(method(source, s) for s in signatures)
            + RESTORE + method(source, "- (void)notifyCompletion {")
            + method(source, "- (void)close {") + method(source, "- (void)enteredForeground:")
            + method(source, "- (void)applyEnvironment:")
            + method(source, "- (void)refreshRecoveryState {")
            + method(source, "- (void)restore {") + SCENARIOS)
    with tempfile.TemporaryDirectory(prefix="shadow-backup-pagination-") as directory:
        temp = Path(directory)
        harness = temp / "main.m"
        harness.write_text(code)
        binary = temp / "check"
        subprocess.run(["xcrun", "clang", "-fobjc-arc", "-fblocks", "-Wall", "-Wextra", "-Werror",
                        "-fsanitize=address,undefined", "-fno-omit-frame-pointer", "-g", "-O1",
                        "-framework", "Foundation", "-framework", "CoreGraphics", "-I" + str(ROOT / "src/Shadow.app"),
                        "-I" + str(ROOT / "sdk/AppState"),
                        str(harness), str(ROOT / "src/Shadow.app/Services/RegionPresentation.m"), "-o", str(binary)], check=True)
        env = dict(os.environ, ASAN_OPTIONS="detect_leaks=0:abort_on_error=1",
                   UBSAN_OPTIONS="halt_on_error=1:print_stacktrace=1")
        subprocess.run([str(binary)], env=env, check=True, timeout=30)


if __name__ == "__main__":
    main()
