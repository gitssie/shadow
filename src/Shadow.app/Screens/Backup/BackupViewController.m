#import "BackupViewController.h"
#import "BackupActionsViewController.h"
#import "BackupMetadataViewController.h"
#import "BackupBusinessViewController.h"
#import "Screens/Home/IPSwitchDialogViewController.h"
#import "Views/SheetViewController.h"
#import "Services/BackupService.h"
#import "Services/BackupPolicy.h"
#import "Services/BackupPresentation.h"
#import "Services/OperationCoordinator.h"
#import "Services/InstalledApplications.h"
#import "Views/AppSelectorView.h"
#import "Appearance/Theme.h"
#import <Shadow/Fingerprint.h>
#import "../../../AppState/BackupStatus.h"
#import "../../../../sdk/AppState/SHDWAppStateCatalogQuery.h"

static NSString *const SelectedApplicationKey = @"SelectedApplicationBundleIdentifier";
static NSString *CanonicalIDFV(NSString *value) { return [value isKindOfClass:NSString.class] ? [[NSUUID alloc] initWithUUIDString:value].UUIDString : nil; }
static NSString *Abbreviate(NSString *value) { return value.length > 16 ? [NSString stringWithFormat:@"%@…%@", [value substringToIndex:8], [value substringFromIndex:value.length - 6]] : (value ?: @"—"); }
static NSString *BackupDate(id value) { if (![value isKindOfClass:NSDate.class]) return @"—"; NSDateFormatter *format = [NSDateFormatter new]; format.dateFormat = @"MM-dd HH:mm"; return [format stringFromDate:value]; }
static UIColor *BusinessColor(NSString *status) {
    if ([status isEqual:@"listing"]) return UIColor.systemIndigoColor;
    if ([status isEqual:@"listed"]) return SHDWAccent();
    if ([status isEqual:@"ordered"]) return [UIColor colorWithRed:235/255.0 green:90/255.0 blue:40/255.0 alpha:1];
    if ([status isEqual:@"printed"] || [status isEqual:@"awaiting_inspection"]) return UIColor.systemOrangeColor;
    if ([status isEqual:@"shipped"]) return UIColor.systemBlueColor;
    if ([status isEqual:@"withdrawing"]) return UIColor.systemPurpleColor;
    if ([status isEqual:@"completed"]) return UIColor.systemGreenColor;
    if ([status isEqual:@"item_verification"]) return [SHDWDestructiveColor() colorWithAlphaComponent:0.85];
    if ([status isEqual:@"dead"]) return SHDWDestructiveColor();
    return UIColor.secondaryLabelColor;
}
static NSString *ProgressTitle(NSDictionary *event) {
    NSString *stage = event[@"stage"] ?: @"";
    if ([stage containsString:@"verify"] || [stage isEqual:@"recheck"]) return SHDWText(@"Verifying backup");
    if ([event[@"phase"] isEqual:@"restore"]) return SHDWText(@"Restoring data");
    return SHDWText(@"Backing up data");
}
@interface SHDWBackupButton : UIButton
@property(nonatomic, strong) UIActivityIndicatorView *spinner;
@property(nonatomic, strong) UIImageView *symbol;
- (void)setWorking:(BOOL)working;
@end
@implementation SHDWBackupButton
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) { self.backgroundColor = SHDWAccent(); self.layer.cornerRadius = 14; self.titleLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleHeadline] scaledFontForFont:[UIFont systemFontOfSize:16 weight:UIFontWeightSemibold]]; self.titleLabel.adjustsFontForContentSizeCategory = YES; [self setTitleColor:UIColor.whiteColor forState:UIControlStateNormal]; [self setTitleColor:[UIColor.whiteColor colorWithAlphaComponent:0.7] forState:UIControlStateDisabled]; self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium]; self.spinner.color = UIColor.whiteColor; self.spinner.hidesWhenStopped = YES; self.spinner.userInteractionEnabled = NO; [self addSubview:self.spinner]; self.symbol = [[UIImageView alloc] initWithImage:SHDWSymbol(@"square.and.arrow.up", 20)]; self.symbol.tintColor = UIColor.whiteColor; self.symbol.contentMode = UIViewContentModeScaleAspectFit; self.symbol.userInteractionEnabled = NO; [self addSubview:self.symbol]; }
    return self;
}
- (void)setWorking:(BOOL)working { self.symbol.hidden = working; if (working) [self.spinner startAnimating]; else [self.spinner stopAnimating]; [self setNeedsLayout]; }
- (void)layoutSubviews { [super layoutSubviews]; CGSize title = [self.titleLabel sizeThatFits:CGSizeMake(MAX(0, self.bounds.size.width - 60), self.bounds.size.height)]; CGFloat x = (self.bounds.size.width - title.width - 28) / 2; self.spinner.frame = CGRectMake(x, (self.bounds.size.height - 20) / 2, 20, 20); self.symbol.frame = self.spinner.frame; self.titleLabel.frame = CGRectMake(x + 28, (self.bounds.size.height - title.height) / 2, title.width, title.height); }
@end

@interface SHDWRestoreViewController : SHDWSheetViewController
@property(nonatomic, strong) SHDWInstalledApplication *application;
@property(nonatomic, strong) NSDictionary *snapshot;
@property(nonatomic) BOOL sameIDFV;
@property(nonatomic, strong) SHDWBackupService *service;
@property(nonatomic, strong) UISwitch *saveCurrent;
@property(nonatomic, strong) SHDWBackupButton *action;
@property(nonatomic, strong) UILabel *status;
@property(nonatomic, strong) UIStackView *saveRow;
@property(nonatomic, strong) UILabel *hint;
@property(nonatomic, copy) void (^completion)(void);
@property(nonatomic) BOOL completed;
@property(nonatomic) BOOL requiresRecovery;
@property(nonatomic) BOOL requiresCurrentBackup;
@property(nonatomic) BOOL retryCatalog;
@property(nonatomic) BOOL savePreference;
@end
@implementation SHDWRestoreViewController
- (void)viewDidLoad {
    self.sheetTitle = SHDWText(SHDWBackupFinalizationOnly(self.snapshot, self.sameIDFV) ? @"Finish verification" : @"Restore backup"); self.sheetIcon = [SHDWInstalledApplications iconForApplication:self.application];
    [super viewDidLoad]; self.view.accessibilityIdentifier = @"backup.restore-sheet";
    UIStackView *card = [UIStackView new]; card.axis = UILayoutConstraintAxisVertical; card.spacing = 16; card.backgroundColor = UIColor.whiteColor; card.layer.cornerRadius = 16; card.layoutMarginsRelativeArrangement = YES; card.layoutMargins = UIEdgeInsetsMake(14, 16, 14, 16);
    UILabel *name = [UILabel new]; name.text = self.snapshot[@"title"]; name.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:[UIFont systemFontOfSize:15 weight:UIFontWeightMedium]]; name.adjustsFontForContentSizeCategory = YES; name.textColor = SHDWInk(); name.numberOfLines = 0;
    UILabel *date = [UILabel new]; date.text = BackupDate(self.snapshot[@"date"]); date.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption1] scaledFontForFont:[UIFont systemFontOfSize:12]]; date.adjustsFontForContentSizeCategory = YES; date.textColor = UIColor.secondaryLabelColor;
    UIStackView *details = [[UIStackView alloc] initWithArrangedSubviews:@[name, date]]; details.axis = UILayoutConstraintAxisVertical; details.spacing = 4; [card addArrangedSubview:details];
    UILabel *save = [UILabel new]; save.text = SHDWText(@"Back up current data first"); save.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:[UIFont systemFontOfSize:15]]; save.adjustsFontForContentSizeCategory = YES; save.textColor = SHDWInk(); save.numberOfLines = 0;
    BOOL recovery = [self.snapshot[@"restorePending"] boolValue]; self.requiresRecovery = recovery; self.savePreference = YES;
    self.saveCurrent = [UISwitch new]; self.saveCurrent.onTintColor = SHDWAccent(); self.saveCurrent.on = !self.sameIDFV && !recovery; self.saveCurrent.accessibilityIdentifier = @"backup.restore.save-current"; [self.saveCurrent addTarget:self action:@selector(updateTitle) forControlEvents:UIControlEventValueChanged];
    self.saveCurrent.enabled = !self.requiresCurrentBackup && !self.sameIDFV && !recovery;
    self.saveRow = [[UIStackView alloc] initWithArrangedSubviews:@[save, self.saveCurrent]]; self.saveRow.spacing = 12; self.saveRow.alignment = UIStackViewAlignmentCenter; [self.saveCurrent setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal]; [card addArrangedSubview:self.saveRow]; self.saveRow.hidden = self.sameIDFV || recovery;
    self.hint = [UILabel new]; self.hint.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleFootnote] scaledFontForFont:[UIFont systemFontOfSize:12]]; self.hint.adjustsFontForContentSizeCategory = YES; self.hint.textColor = UIColor.secondaryLabelColor; self.hint.numberOfLines = 0; self.hint.text = SHDWText(SHDWBackupFinalizationOnly(self.snapshot, self.sameIDFV) ? @"Verify the restored data and finish the interrupted operation." : (self.sameIDFV && ![self.snapshot[@"resetPending"] boolValue] ? @"This backup belongs to the current IDFV and cannot be restored." : (recovery ? @"Retry the interrupted restore without backing up partial data." : @"The restored fingerprint stays locked.")));
    self.action = [SHDWBackupButton new]; self.action.symbol.image = SHDWSymbol(@"square.and.arrow.down", 20); [self.action.heightAnchor constraintGreaterThanOrEqualToConstant:48].active = YES; self.action.accessibilityIdentifier = @"backup.restore.confirm"; [self.action addTarget:self action:@selector(restore) forControlEvents:UIControlEventTouchUpInside];
    self.status = [UILabel new]; self.status.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleFootnote] scaledFontForFont:[UIFont systemFontOfSize:12]]; self.status.adjustsFontForContentSizeCategory = YES; self.status.numberOfLines = 0; self.status.hidden = YES; self.status.accessibilityIdentifier = @"backup.restore.status";
    for (UIView *view in @[card, self.hint, self.action, self.status]) [self.contentStack addArrangedSubview:view]; self.action.enabled = SHDWBackupCanRestore(self.snapshot, self.sameIDFV); [self updateTitle];
    [self refreshRecoveryState];
}
- (void)updateTitle {
    if (self.requiresCurrentBackup && !self.sameIDFV && !self.requiresRecovery) self.saveCurrent.on = YES;
    BOOL finalizing = SHDWBackupFinalizationOnly(self.snapshot, self.sameIDFV);
    [self.action setTitle:SHDWText(finalizing ? @"Finish verification" : (self.saveCurrent.on ? @"Back up and restore" : @"Restore backup")) forState:UIControlStateNormal];
    self.action.symbol.image = SHDWSymbol(finalizing ? @"checkmark.shield" : @"square.and.arrow.down", 20);
}
- (void)notifyCompletion {
    void (^completion)(void) = self.completion; self.completion = nil;
    if (completion) completion();
}
- (void)close {
    if (self.service.running || self.isBeingDismissed) return;
    [self notifyCompletion];
    [self dismissViewControllerAnimated:YES completion:nil];
}
- (void)refreshRecoveryState {
    BOOL retrying = self.retryCatalog;
    self.action.enabled = NO; self.saveCurrent.enabled = NO; [self.action setWorking:YES];
    __weak typeof(self) weakSelf = self;
    [self.service loadCatalogForSearch:@"" region:nil offset:0 refresh:NO ascending:NO completion:^(NSDictionary *result, NSError *error) {
        typeof(self) self = weakSelf; if (!self) return;
        [self.action setWorking:NO];
        self.retryCatalog = error != nil || !result;
        if (self.retryCatalog) {
            self.status.text = error.localizedDescription ?: SHDWText(@"Backup unavailable");
            self.status.textColor = UIColor.systemRedColor; self.status.hidden = NO;
            self.action.enabled = YES;
            [self.action setTitle:SHDWText(@"Try again") forState:UIControlStateNormal];
            [self requestSheetLayout];
            return;
        }
        if (retrying) self.status.hidden = YES;
        NSString *selected = CanonicalIDFV(self.snapshot[@"idfv"]);
        NSDictionary *recovery = result[@"recoverySnapshot"];
        NSDictionary *active = result[@"currentSnapshot"];
        NSDictionary *updated = nil;
        if ([selected isEqual:CanonicalIDFV(recovery[@"idfv"])]) updated = recovery;
        else if ([selected isEqual:CanonicalIDFV(active[@"idfv"])]) updated = active;
        else for (NSDictionary *item in result[@"items"])
            if ([selected isEqual:CanonicalIDFV(item[@"idfv"])]) { updated = item; break; }
        self.requiresRecovery = [result[@"restorePending"] boolValue];
        if (!updated) {
            NSMutableDictionary *unlisted = [self.snapshot mutableCopy];
            unlisted[@"restorePending"] = @(self.requiresRecovery);
            [unlisted removeObjectForKey:@"recoverySource"];
            [unlisted removeObjectForKey:@"resetPending"];
            [unlisted removeObjectForKey:@"finalizationPending"];
            updated = unlisted;
        }
        self.snapshot = updated;
        NSString *current = CanonicalIDFV(result[@"currentIDFV"]);
        self.sameIDFV = [current isEqual:selected];
        self.saveRow.hidden = self.sameIDFV || self.requiresRecovery;
        self.requiresCurrentBackup = !current || active.count > 0;
        self.saveCurrent.on = !self.sameIDFV && !self.requiresRecovery &&
            (self.requiresCurrentBackup || self.savePreference);
        self.saveCurrent.enabled = !self.completed && !self.sameIDFV && !self.requiresRecovery && !self.requiresCurrentBackup;
        self.action.enabled = SHDWBackupCanRestore(updated, self.sameIDFV);
        self.hint.text = SHDWText(SHDWBackupFinalizationOnly(updated, self.sameIDFV) ? @"Verify the restored data and finish the interrupted operation." :
            (self.requiresRecovery ? @"Retry the interrupted restore without backing up partial data." :
            (self.sameIDFV ? @"This backup belongs to the current IDFV and cannot be restored." : @"The restored fingerprint stays locked.")));
        [self updateTitle]; [self requestSheetLayout];
    }];
}
- (void)restore {
    if (self.retryCatalog && !self.service.running && ![SHDWOperationCoordinator isRunning]) {
        [self refreshRecoveryState];
        return;
    }
    if (!SHDWBackupCanRestore(self.snapshot, self.sameIDFV) || self.completed || self.service.running || [SHDWOperationCoordinator isRunning]) return;
    self.action.enabled = NO; self.saveCurrent.enabled = NO; self.closeButton.enabled = NO; self.modalInPresentation = YES;
    BOOL finalizing = SHDWBackupFinalizationOnly(self.snapshot, self.sameIDFV);
    if (!self.sameIDFV && !self.requiresRecovery) self.savePreference = self.saveCurrent.on;
    BOOL backupCurrent = !self.sameIDFV && !self.requiresRecovery && (self.requiresCurrentBackup || self.savePreference);
    [self.action setWorking:YES]; [self.action setTitle:SHDWText(finalizing ? @"Verifying backup" : @"Preparing restore") forState:UIControlStateNormal]; self.status.text = nil; self.status.hidden = YES;
    __weak typeof(self) weakSelf = self;
    [self.service performAction:@"restore" request:@{@"idfv": self.snapshot[@"idfv"], @"saveCurrent": @(backupCurrent)} progress:^(NSDictionary *event) {
        typeof(self) self = weakSelf; if (!self) return;
        if (finalizing) return;
        NSString *stage = event[@"stage"];
        if ([@[@"prepare-worker", @"open-backup", @"read-identity", @"validate-state"] containsObject:stage ?: @""])
            [self.action setTitle:SHDWText(@"Preparing restore") forState:UIControlStateNormal];
        else if ([stage isEqual:@"stop"])
            [self.action setTitle:SHDWText(@"Waiting for app to close") forState:UIControlStateNormal];
        else if ([event[@"phase"] isEqual:@"backup"])
            [self.action setTitle:SHDWText(@"Backing up data") forState:UIControlStateNormal];
        else if ([event[@"phase"] isEqual:@"restore"])
            [self.action setTitle:SHDWText(@"Restoring data") forState:UIControlStateNormal];
    } completion:^(id result, NSError *error) {
        typeof(self) self = weakSelf; if (!self) return; (void)result;
        [self.action setWorking:NO]; self.closeButton.enabled = YES; self.modalInPresentation = NO; self.completed = error == nil;
        self.requiresRecovery = self.requiresRecovery || [error.userInfo[@"stateMayBePartial"] boolValue];
        if (self.requiresRecovery) { self.saveCurrent.on = NO; self.saveRow.hidden = YES; self.hint.text = SHDWText(@"Retry the interrupted restore without backing up partial data."); }
        self.action.enabled = error && SHDWBackupCanRestore(self.snapshot, self.sameIDFV);
        self.saveCurrent.enabled = !self.completed && !self.sameIDFV && !self.requiresRecovery && !self.requiresCurrentBackup;
        self.status.textColor = UIColor.systemRedColor; self.status.hidden = error == nil;
        self.status.text = error.localizedDescription;
        if (error) {
            [self updateTitle]; [self refreshRecoveryState];
        } else {
            [self.action setTitle:SHDWText(@"Restore completed") forState:UIControlStateNormal];
            self.action.symbol.image = SHDWSymbol(@"checkmark.circle", 20);
            self.hint.hidden = YES;
            [self notifyCompletion];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                typeof(self) self = weakSelf;
                if (self.completed && self.presentingViewController.presentedViewController == self && !self.isBeingDismissed)
                    [self close];
            });
        }
        [self requestSheetLayout]; UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, error ? error.localizedDescription : SHDWText(@"Restore completed"));
    }];
}
@end

@interface SHDWDeleteBackupViewController : SHDWSheetViewController
@property(nonatomic, strong) SHDWInstalledApplication *application;
@property(nonatomic, copy) NSDictionary *snapshot;
@property(nonatomic, copy) void (^confirm)(void);
@property(nonatomic) BOOL finishing;
@end
@implementation SHDWDeleteBackupViewController
- (void)viewDidLoad {
    self.sheetTitle = SHDWText(@"Delete backup?"); self.sheetIcon = [SHDWInstalledApplications iconForApplication:self.application]; [super viewDidLoad]; self.view.accessibilityIdentifier = @"backup.delete-sheet";
    UILabel *name = [UILabel new]; name.text = self.snapshot[@"title"]; name.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:[UIFont systemFontOfSize:15]]; name.adjustsFontForContentSizeCategory = YES; name.textColor = SHDWInk(); name.numberOfLines = 0;
    UILabel *date = [UILabel new]; date.text = BackupDate(self.snapshot[@"date"]); date.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption1] scaledFontForFont:[UIFont systemFontOfSize:12]]; date.adjustsFontForContentSizeCategory = YES; date.textColor = UIColor.secondaryLabelColor;
    UIStackView *card = [[UIStackView alloc] initWithArrangedSubviews:@[name, date]]; card.axis = UILayoutConstraintAxisVertical; card.spacing = 4; card.backgroundColor = UIColor.whiteColor; card.layer.cornerRadius = 16; card.layoutMarginsRelativeArrangement = YES; card.layoutMargins = UIEdgeInsetsMake(14, 16, 14, 16);
    UIButton *remove = SHDWSheetPrimaryButton(SHDWText(@"Delete backup"), @"trash", self, @selector(deleteBackup)); remove.backgroundColor = SHDWDestructiveColor(); remove.accessibilityIdentifier = @"backup.delete.confirm";
    [self.contentStack addArrangedSubview:card]; [self.contentStack addArrangedSubview:remove];
}
- (void)deleteBackup {
    if (self.finishing || [SHDWOperationCoordinator isRunning]) return;
    self.finishing = YES; self.view.userInteractionEnabled = NO; void (^confirm)(void) = self.confirm;
    [self dismissViewControllerAnimated:YES completion:^{ if (confirm) confirm(); }];
}
@end

@interface SHDWBackupViewController () <UITableViewDataSource, UITableViewDelegate, UIGestureRecognizerDelegate>
@property(nonatomic, strong) SHDWAppSelectorView *selector;
@property(nonatomic, strong) NSLayoutConstraint *selectorHeight;
@property(nonatomic, strong) SHDWBackupButton *action;
@property(nonatomic, strong) UILabel *status;
@property(nonatomic, strong) UITableView *table;
@property(nonatomic, strong) NSLayoutConstraint *tableHeight;
@property(nonatomic, strong) UIView *searchOverlay;
@property(nonatomic, strong) UISearchTextField *searchField;
@property(nonatomic, copy) NSArray<NSDictionary *> *visibleCatalog;
@property(nonatomic, strong) UIImageView *emptyIcon;
@property(nonatomic, strong) UIActivityIndicatorView *listSpinner;
@property(nonatomic, strong) UIView *listBackground;
@property(nonatomic, copy) NSArray<SHDWInstalledApplication *> *applications;
@property(nonatomic, strong) SHDWInstalledApplication *selected;
@property(nonatomic, copy) NSArray<NSDictionary *> *catalog;
@property(nonatomic, copy) NSString *liveIDFV;
@property(nonatomic, strong) SHDWBackupService *service;
@property(nonatomic) BOOL loading;
@property(nonatomic) BOOL loadingMore;
@property(nonatomic) BOOL reloadPending;
@property(nonatomic) BOOL catalogFailed;
@property(nonatomic) BOOL catalogErrorVisible;
@property(nonatomic) BOOL working;
@property(nonatomic) NSUInteger loadGeneration;
@property(nonatomic, copy) NSDictionary *currentBackup;
@property(nonatomic) BOOL restorePending;
@property(nonatomic, copy) NSDictionary *recoverySnapshot;
@property(nonatomic) BOOL hasMore;
@property(nonatomic) NSUInteger nextOffset;
@property(nonatomic) BOOL queryPending;
@property(nonatomic) BOOL dateAscending;
@property(nonatomic, strong) UIButton *sortButton;
@property(nonatomic, strong) UIButton *regionButton;
@property(nonatomic, copy) NSString *regionFilter;
@property(nonatomic, strong) UIButton *businessFilterButton;
@property(nonatomic, copy) NSString *businessFilter;
@property(nonatomic) BOOL onlyWithBusinessStatus;
@property(nonatomic, strong) NSNumber *orderedFrom;
@property(nonatomic, strong) NSNumber *orderedTo;
@property(nonatomic, copy) NSString *orderDateFilter;
@property(nonatomic) BOOL sortByOrderDate;
@property(nonatomic) BOOL refreshCatalog;
@property(nonatomic, strong) UIActivityIndicatorView *pagingSpinner;
@end
@implementation SHDWBackupViewController
@synthesize catalog = _catalog;
- (void)setCatalog:(NSArray<NSDictionary *> *)catalog {
    _catalog = [catalog copy] ?: @[];
    self.visibleCatalog = _catalog;
}
- (void)viewDidLoad {
    [super viewDidLoad]; self.title = SHDWText(@"Data backups"); self.view.backgroundColor = SHDWBackground(); self.view.accessibilityIdentifier = @"backup.screen";
    self.selector = [SHDWAppSelectorView new]; self.selector.accessibilityIdentifier = @"backup.application-selector"; __weak typeof(self) weakSelf = self;
    self.selector.heightChanged = ^(CGFloat height, BOOL animated) { typeof(self) self = weakSelf; if (!self) return; self.selectorHeight.constant = height; [self.view bringSubviewToFront:self.selector]; if (self.searchOverlay && !self.searchOverlay.hidden) [self.view bringSubviewToFront:self.searchOverlay]; if (animated) [UIView animateWithDuration:0.22 animations:^{ [self.view layoutIfNeeded]; }]; };
    self.selector.selectionChanged = ^(SHDWInstalledApplication *application) { typeof(self) self = weakSelf; if (!self || self.working || [SHDWOperationCoordinator isRunning]) return; [self closeSearch]; self.selected = application; [NSUserDefaults.standardUserDefaults setObject:application.bundleIdentifier forKey:SelectedApplicationKey]; [self showSelection]; };
    self.action = [SHDWBackupButton new]; self.action.accessibilityIdentifier = @"backup.current"; [self.action addTarget:self action:@selector(backupCurrent) forControlEvents:UIControlEventTouchUpInside];
    self.status = [UILabel new]; self.status.font = [UIFont systemFontOfSize:12]; self.status.numberOfLines = 0; self.status.textColor = UIColor.secondaryLabelColor; self.status.accessibilityIdentifier = @"backup.status"; self.status.hidden = YES;
    self.table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain]; self.table.backgroundColor = UIColor.clearColor; self.table.layer.cornerRadius = 18; self.table.clipsToBounds = YES; self.table.rowHeight = 60; self.table.dataSource = self; self.table.delegate = self; self.table.separatorInset = UIEdgeInsetsMake(0, 16, 0, 16); self.table.separatorColor = [SHDWInk() colorWithAlphaComponent:0.06]; self.table.tableFooterView = [UIView new]; self.table.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag; self.table.accessibilityIdentifier = @"backup.snapshots";
    self.pagingSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.pagingSpinner.color = SHDWAccent(); self.pagingSpinner.hidesWhenStopped = YES;
    self.pagingSpinner.frame = CGRectMake(0, 0, 200, 44);
    self.pagingSpinner.isAccessibilityElement = YES; self.pagingSpinner.accessibilityLabel = SHDWText(@"Loading backups");
    self.pagingSpinner.accessibilityIdentifier = @"backup.loading-more";
    self.emptyIcon = [[UIImageView alloc] initWithImage:SHDWSymbol(@"tray", 28)]; self.emptyIcon.tintColor = [SHDWAccent() colorWithAlphaComponent:0.45]; self.emptyIcon.contentMode = UIViewContentModeScaleAspectFit; self.emptyIcon.isAccessibilityElement = YES; self.emptyIcon.accessibilityLabel = SHDWText(@"No backups yet"); self.emptyIcon.accessibilityIdentifier = @"backup.empty";
    self.listSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium]; self.listSpinner.color = SHDWAccent(); self.listSpinner.hidesWhenStopped = YES; self.listSpinner.isAccessibilityElement = YES; self.listSpinner.accessibilityLabel = SHDWText(@"Loading backups"); self.listSpinner.accessibilityIdentifier = @"backup.loading";
    self.listBackground = [UIView new]; self.table.backgroundView = self.listBackground;
    UIStackView *emptyContent = [[UIStackView alloc] initWithArrangedSubviews:@[self.listSpinner, self.emptyIcon]]; emptyContent.axis = UILayoutConstraintAxisVertical; emptyContent.alignment = UIStackViewAlignmentCenter; emptyContent.spacing = 12; emptyContent.translatesAutoresizingMaskIntoConstraints = NO; [self.listBackground addSubview:emptyContent];
    [NSLayoutConstraint activateConstraints:@[[emptyContent.centerXAnchor constraintEqualToAnchor:self.listBackground.centerXAnchor], [emptyContent.centerYAnchor constraintEqualToAnchor:self.listBackground.centerYAnchor], [emptyContent.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.listBackground.leadingAnchor constant:16], [emptyContent.trailingAnchor constraintLessThanOrEqualToAnchor:self.listBackground.trailingAnchor constant:-16], [self.emptyIcon.widthAnchor constraintEqualToConstant:32], [self.emptyIcon.heightAnchor constraintEqualToConstant:32]]];
    for (UIView *view in @[self.selector, self.action, self.status, self.table]) { view.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:view]; }
    self.selectorHeight = [self.selector.heightAnchor constraintEqualToConstant:70]; self.selectorHeight.active = YES; self.tableHeight = [self.table.heightAnchor constraintEqualToConstant:140]; self.tableHeight.priority = UILayoutPriorityDefaultHigh; self.tableHeight.active = YES;
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[[self.selector.topAnchor constraintEqualToAnchor:safe.topAnchor constant:SHDWPageTopSpacing], [self.selector.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16], [self.selector.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16], [self.action.topAnchor constraintEqualToAnchor:self.selector.topAnchor constant:86], [self.action.leadingAnchor constraintEqualToAnchor:self.selector.leadingAnchor], [self.action.trailingAnchor constraintEqualToAnchor:self.selector.trailingAnchor], [self.action.heightAnchor constraintEqualToConstant:48], [self.status.topAnchor constraintEqualToAnchor:self.action.bottomAnchor constant:8], [self.status.leadingAnchor constraintEqualToAnchor:self.action.leadingAnchor constant:4], [self.status.trailingAnchor constraintEqualToAnchor:self.action.trailingAnchor constant:-4], [self.table.topAnchor constraintEqualToAnchor:self.status.bottomAnchor constant:10], [self.table.leadingAnchor constraintEqualToAnchor:self.selector.leadingAnchor], [self.table.trailingAnchor constraintEqualToAnchor:self.selector.trailingAnchor], [self.table.bottomAnchor constraintLessThanOrEqualToAnchor:safe.bottomAnchor constant:-16]]];
    UIButton *searchButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [searchButton setImage:SHDWSymbol(@"magnifyingglass", 16) forState:UIControlStateNormal]; [searchButton addTarget:self action:@selector(toggleSearch) forControlEvents:UIControlEventTouchUpInside];
    searchButton.tintColor = SHDWAccent(); searchButton.accessibilityLabel = SHDWText(@"Search backups"); searchButton.accessibilityIdentifier = @"backup.search.toggle";
    self.sortButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.sortButton setImage:SHDWSymbol(@"clock", 16) forState:UIControlStateNormal]; [self.sortButton addTarget:self action:@selector(toggleDateOrder) forControlEvents:UIControlEventTouchUpInside];
    self.sortButton.tintColor = SHDWAccent(); self.sortButton.accessibilityLabel = SHDWText(@"Newest first"); self.sortButton.accessibilityIdentifier = @"backup.sort.toggle";
    self.regionButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.regionButton setImage:SHDWRegionFilterSymbol(nil) forState:UIControlStateNormal]; [self.regionButton addTarget:self action:@selector(toggleRegion) forControlEvents:UIControlEventTouchUpInside];
    self.regionButton.tintColor = SHDWAccent(); self.regionButton.accessibilityLabel = SHDWText(@"Region"); self.regionButton.accessibilityIdentifier = @"backup.region.toggle";
    self.businessFilterButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.businessFilterButton.accessibilityLabel = SHDWText(@"Filter backups"); self.businessFilterButton.accessibilityIdentifier = @"backup.business-filter";
    [self.businessFilterButton addTarget:self action:@selector(toggleBusinessStatusFilter) forControlEvents:UIControlEventTouchUpInside];
    self.businessFilterButton.showsMenuAsPrimaryAction = NO; [self updateBusinessFilterMenu];
    UIStackView *tools = [[UIStackView alloc] initWithArrangedSubviews:@[self.regionButton, self.businessFilterButton, self.sortButton, searchButton]]; tools.spacing = 0; tools.alignment = UIStackViewAlignmentCenter;
    for (UIButton *button in tools.arrangedSubviews) { [button.widthAnchor constraintEqualToConstant:32].active = YES; [button.heightAnchor constraintEqualToConstant:44].active = YES; }
    [tools.widthAnchor constraintEqualToConstant:128].active = YES; [tools.heightAnchor constraintEqualToConstant:44].active = YES;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:tools];
    UIButton *ipSwitchButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [ipSwitchButton setImage:SHDWIPSwitchSymbol(20) forState:UIControlStateNormal]; ipSwitchButton.tintColor = SHDWAccent();
    [ipSwitchButton addTarget:self action:@selector(chooseIPSwitch) forControlEvents:UIControlEventTouchUpInside];
    ipSwitchButton.accessibilityLabel = SHDWText(@"Switch IP"); ipSwitchButton.accessibilityIdentifier = @"backup.switch-ip";
    [ipSwitchButton.widthAnchor constraintEqualToConstant:32].active = YES; [ipSwitchButton.heightAnchor constraintEqualToConstant:44].active = YES;
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:ipSwitchButton];
    self.searchOverlay = [UIView new]; self.searchOverlay.backgroundColor = UIColor.whiteColor; self.searchOverlay.layer.cornerRadius = 16; self.searchOverlay.layer.shadowColor = UIColor.blackColor.CGColor; self.searchOverlay.layer.shadowOpacity = 0.12; self.searchOverlay.layer.shadowRadius = 12; self.searchOverlay.layer.shadowOffset = CGSizeMake(0, 4); self.searchOverlay.hidden = YES; self.searchOverlay.accessibilityIdentifier = @"backup.search.overlay"; self.searchOverlay.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:self.searchOverlay];
    self.searchField = [UISearchTextField new]; self.searchField.placeholder = SHDWText(@"Search titles and notes"); self.searchField.accessibilityLabel = self.searchField.placeholder; self.searchField.accessibilityIdentifier = @"backup.search.field"; self.searchField.backgroundColor = UIColor.clearColor; self.searchField.textColor = SHDWInk(); self.searchField.tintColor = SHDWAccent(); self.searchField.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:[UIFont systemFontOfSize:15]]; self.searchField.adjustsFontForContentSizeCategory = YES; self.searchField.clearButtonMode = UITextFieldViewModeWhileEditing; self.searchField.returnKeyType = UIReturnKeyDone; self.searchField.autocorrectionType = UITextAutocorrectionTypeNo; self.searchField.autocapitalizationType = UITextAutocapitalizationTypeNone; [self.searchField addTarget:self action:@selector(searchChanged) forControlEvents:UIControlEventEditingChanged]; [self.searchField addTarget:self action:@selector(finishSearchEditing) forControlEvents:UIControlEventEditingDidEndOnExit];
    self.searchField.translatesAutoresizingMaskIntoConstraints = NO; [self.searchOverlay addSubview:self.searchField];
    [NSLayoutConstraint activateConstraints:@[[self.searchOverlay.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8], [self.searchOverlay.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16], [self.searchOverlay.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16], [self.searchField.topAnchor constraintEqualToAnchor:self.searchOverlay.topAnchor constant:6], [self.searchField.bottomAnchor constraintEqualToAnchor:self.searchOverlay.bottomAnchor constant:-6], [self.searchField.leadingAnchor constraintEqualToAnchor:self.searchOverlay.leadingAnchor constant:10], [self.searchField.trailingAnchor constraintEqualToAnchor:self.searchOverlay.trailingAnchor constant:-10], [self.searchField.heightAnchor constraintGreaterThanOrEqualToConstant:40], [self.table.bottomAnchor constraintLessThanOrEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor constant:-12]]];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(activityChanged) name:SHDWOperationDidChangeNotification object:nil]; [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(reloadApplications) name:UIApplicationWillEnterForegroundNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(orderDateContextChanged) name:UIApplicationSignificantTimeChangeNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(orderDateContextChanged) name:NSSystemTimeZoneDidChangeNotification object:nil];
    UITapGestureRecognizer *outside = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(collapseSelector)]; outside.cancelsTouchesInView = NO; outside.delegate = self; [self.view addGestureRecognizer:outside];
}
- (void)chooseIPSwitch {
    if (self.working) return;
    [self closeSearch];
    [self.selector setExpanded:NO animated:NO];
    [SHDWIPSwitchDialogViewController presentFromViewController:self];
}
- (void)toggleDateOrder {
    if (self.loading || self.working || [SHDWOperationCoordinator isRunning]) return;
    self.dateAscending = !self.dateAscending;
    self.sortButton.tintColor = self.dateAscending ? UIColor.secondaryLabelColor : SHDWAccent();
    self.sortButton.accessibilityLabel = SHDWText(self.dateAscending ? @"Oldest first" : @"Newest first");
    [self loadCatalog];
}
- (NSString *)effectiveBusinessFilter {
    return self.onlyWithBusinessStatus ? SHDWAppStateCatalogBusinessStatusSet : self.businessFilter;
}
- (void)toggleBusinessStatusFilter {
    if (self.loading || self.working || [SHDWOperationCoordinator isRunning]) return;
    self.onlyWithBusinessStatus = !self.onlyWithBusinessStatus;
    [self updateBusinessFilterMenu];
    [self loadCatalog];
}
- (void)updateBusinessFilterMenu {
    __weak typeof(self) weakSelf = self;
    NSMutableArray *statuses = [NSMutableArray new];
    for (NSString *status in [@[@""] arrayByAddingObjectsFromArray:SHDWAppStateBusinessStatuses()]) {
        UIAction *choice = [UIAction actionWithTitle:status.length ? SHDWBackupBusinessStatusTitle(status) : SHDWText(@"All statuses") image:nil identifier:nil handler:^(__unused UIAction *action) {
            typeof(self) self = weakSelf; if (!self || self.loading || self.working || [SHDWOperationCoordinator isRunning]) return;
            self.onlyWithBusinessStatus = NO;
            self.businessFilter = status.length ? status : nil; [self updateBusinessFilterMenu]; [self loadCatalog];
        }];
        choice.state = !self.onlyWithBusinessStatus && [(self.businessFilter ?: @"") isEqual:status] ? UIMenuElementStateOn : UIMenuElementStateOff; [statuses addObject:choice];
    }
    NSMutableArray *dates = [NSMutableArray new];
    for (NSString *period in @[@"all", @"today", @"week"]) {
        NSString *title = [period isEqual:@"today"] ? @"Orders today" : [period isEqual:@"week"] ? @"Orders in the last 7 days" : @"All order dates";
        UIAction *choice = [UIAction actionWithTitle:SHDWText(title) image:nil identifier:nil handler:^(__unused UIAction *action) {
            typeof(self) self = weakSelf; if (!self || self.loading || self.working || [SHDWOperationCoordinator isRunning]) return;
            self.orderDateFilter = period; [self updateRelativeOrderDateFilter];
            [self updateBusinessFilterMenu]; [self loadCatalog];
        }];
        choice.state = [(self.orderDateFilter ?: @"all") isEqual:period] ? UIMenuElementStateOn : UIMenuElementStateOff; [dates addObject:choice];
    }
    NSMutableArray *sorts = [NSMutableArray new];
    for (NSNumber *byOrder in @[@NO, @YES]) {
        UIAction *choice = [UIAction actionWithTitle:SHDWText(byOrder.boolValue ? @"Sort by order date" : @"Sort by backup date") image:nil identifier:nil handler:^(__unused UIAction *action) {
            typeof(self) self = weakSelf; if (!self || self.loading || self.working || [SHDWOperationCoordinator isRunning]) return;
            self.sortByOrderDate = byOrder.boolValue; [self updateBusinessFilterMenu]; [self loadCatalog];
        }];
        choice.state = self.sortByOrderDate == byOrder.boolValue ? UIMenuElementStateOn : UIMenuElementStateOff; [sorts addObject:choice];
    }
    self.businessFilterButton.menu = [UIMenu menuWithTitle:SHDWText(@"Filter backups") children:@[
        [UIMenu menuWithTitle:SHDWText(@"Business status") children:statuses],
        [UIMenu menuWithTitle:SHDWText(@"Order date") children:dates],
        [UIMenu menuWithTitle:SHDWText(@"Sort backups") children:sorts]
    ]];
    BOOL filtered = self.effectiveBusinessFilter.length || self.orderedFrom || self.sortByOrderDate;
    NSString *symbol = self.onlyWithBusinessStatus ? @"line.3.horizontal.decrease.circle.fill" : @"line.3.horizontal.decrease.circle";
    [self.businessFilterButton setImage:SHDWSymbol(symbol, 16) forState:UIControlStateNormal];
    self.businessFilterButton.tintColor = filtered ? SHDWAccent() : UIColor.secondaryLabelColor;
    self.businessFilterButton.accessibilityTraits = UIAccessibilityTraitButton |
        (self.onlyWithBusinessStatus ? UIAccessibilityTraitSelected : 0);
    self.businessFilterButton.accessibilityValue = self.onlyWithBusinessStatus ? nil :
        (self.businessFilter.length ? SHDWBackupBusinessStatusTitle(self.businessFilter) : SHDWText(@"All statuses"));
}
- (void)updateRelativeOrderDateFilter {
    if (!self.orderDateFilter) return;
    NSDictionary *bounds = SHDWBackupOrderDateBounds(self.orderDateFilter, NSDate.date, NSCalendar.currentCalendar);
    self.orderedFrom = bounds[@"orderedFrom"]; self.orderedTo = bounds[@"orderedTo"];
}
- (void)orderDateContextChanged {
    if ([@[@"today", @"week"] containsObject:self.orderDateFilter ?: @""]) [self loadCatalog];
}
- (void)toggleRegion {
    if (self.loading || self.working || [SHDWOperationCoordinator isRunning]) return;
    NSArray<NSString *> *regions = @[@"FR", @"GB", @"US"];
    NSUInteger index = self.regionFilter ? [regions indexOfObject:self.regionFilter] : NSNotFound;
    self.regionFilter = index == NSNotFound ? regions.firstObject : (index + 1 < regions.count ? regions[index + 1] : nil);
    [self.regionButton setImage:SHDWRegionFilterSymbol(self.regionFilter) forState:UIControlStateNormal];
    self.regionButton.accessibilityValue = self.regionFilter;
    [self loadCatalog];
}
- (void)toggleSearch {
    if (!self.searchOverlay.hidden) { [self closeSearch]; return; }
    [self collapseSelector]; self.searchOverlay.hidden = NO; [self.view bringSubviewToFront:self.searchOverlay]; [self.searchField becomeFirstResponder];
}
- (void)closeSearch {
    [self.searchField resignFirstResponder]; self.searchOverlay.hidden = YES; self.searchField.text = @""; [self searchChanged];
}
- (void)finishSearchEditing { [self.searchField resignFirstResponder]; }
- (void)searchChanged {
    self.queryPending = YES;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(loadCatalog) object:nil];
    [self performSelector:@selector(loadCatalog) withObject:nil afterDelay:0.2];
}
- (void)dealloc { [NSObject cancelPreviousPerformRequestsWithTarget:self]; [[NSNotificationCenter defaultCenter] removeObserver:self]; }
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [self.navigationController setNavigationBarHidden:NO animated:animated]; if (!self.working) [self reloadApplications]; }
- (void)collapseSelector { [self.selector setExpanded:NO animated:YES]; }
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldReceiveTouch:(UITouch *)touch { (void)recognizer; return self.selector.expanded && ![touch.view isDescendantOfView:self.selector]; }
- (void)reloadApplications {
    if (self.working || [SHDWOperationCoordinator isRunning]) { self.reloadPending = YES; return; }
    if (self.loading) { self.reloadPending = YES; return; }
    self.reloadPending = NO;
    NSSet *registered = [NSSet setWithArray:[[SHDWFingerprintStore sharedStore] registeredBundleIdentifiers]];
    self.applications = [[SHDWInstalledApplications applications] filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(SHDWInstalledApplication *app, NSDictionary *bindings) { (void)bindings; return [registered containsObject:app.bundleIdentifier]; }]];
    NSString *identifier = [NSUserDefaults.standardUserDefaults stringForKey:SelectedApplicationKey]; self.selected = nil;
    for (SHDWInstalledApplication *application in self.applications) if ([application.bundleIdentifier isEqual:identifier]) { self.selected = application; break; }
    if (!self.selected) self.selected = self.applications.firstObject;
    [self showSelection];
}
- (void)showSelection {
    ++self.loadGeneration; self.loading = NO; self.loadingMore = NO; self.queryPending = NO; self.refreshCatalog = YES;
    if (self.selected) [NSUserDefaults.standardUserDefaults setObject:self.selected.bundleIdentifier forKey:SelectedApplicationKey];
    self.liveIDFV = nil;
    [self.selector showApplication:self.selected fingerprint:self.selected ? [[SHDWFingerprintStore sharedStore] deviceFingerprintForApplication:self.selected.bundleIdentifier] : nil]; [self.selector showApplications:self.applications selected:self.selected]; self.selector.hidden = !self.applications.count;
    self.service = self.selected ? [[SHDWBackupService alloc] initWithBundleIdentifier:self.selected.bundleIdentifier] : nil; self.catalog = @[]; self.currentBackup = nil; self.recoverySnapshot = nil; self.restorePending = NO; self.hasMore = NO; [self.table reloadData]; [self loadCatalog];
}
- (void)loadCatalog {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(loadCatalog) object:nil];
    if (self.loading || self.working || [SHDWOperationCoordinator isRunning]) { self.queryPending = YES; return; }
    [self loadPage:NO];
}
- (void)loadMore {
    if (!self.loading && !self.queryPending && self.hasMore && !self.working && ![SHDWOperationCoordinator isRunning]) [self loadPage:YES];
}
- (void)loadMoreIfNeeded {
    CGFloat visibleBottom = self.table.contentOffset.y + CGRectGetHeight(self.table.bounds) - self.table.adjustedContentInset.bottom;
    if (self.table.contentSize.height > 0 && self.table.contentSize.height - visibleBottom <= 120) [self loadMore];
}
- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if (scrollView == self.table && !self.catalogErrorVisible && (scrollView.dragging || scrollView.decelerating)) [self loadMoreIfNeeded];
}
- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView {
    if (scrollView == self.table) [self loadMoreIfNeeded];
}
- (void)loadPage:(BOOL)append {
    if (!self.service) { self.loading = NO; self.loadingMore = NO; [self updateControls]; return; }
    if (!append) [self updateRelativeOrderDateFilter];
    if (self.catalogErrorVisible) {
        self.status.text = nil; self.status.hidden = YES; self.status.textColor = UIColor.secondaryLabelColor;
        self.catalogErrorVisible = NO;
    }
    NSUInteger generation = ++self.loadGeneration;
    self.loading = YES; self.loadingMore = append; self.queryPending = NO; self.catalogFailed = NO;
    NSString *search = self.searchField.text ?: @"";
    NSString *region = self.regionFilter;
    NSString *business = self.effectiveBusinessFilter;
    NSNumber *orderedFrom = self.orderedFrom, *orderedTo = self.orderedTo;
    BOOL byOrder = self.sortByOrderDate, ascending = self.dateAscending;
    NSUInteger offset = append ? self.nextOffset : 0;
    BOOL refresh = !append && self.refreshCatalog;
    self.refreshCatalog = NO;
    [self updateControls];
    __weak typeof(self) weakSelf = self;
    [self.service loadCatalogForSearch:search region:region businessStatus:business orderedFrom:orderedFrom orderedTo:orderedTo sortByOrderDate:byOrder offset:offset refresh:refresh ascending:ascending completion:^(NSDictionary *page, NSError *error) {
        typeof(self) self = weakSelf; if (!self || generation != self.loadGeneration) return;
        self.loading = NO; self.loadingMore = NO;
        if (self.reloadPending && !self.working && ![SHDWOperationCoordinator isRunning]) { [self reloadApplications]; return; }
        if (self.queryPending || ![search isEqualToString:self.searchField.text ?: @""] || ![(region ?: @"") isEqualToString:(self.regionFilter ?: @"")] ||
            ![(business ?: @"") isEqualToString:self.effectiveBusinessFilter ?: @""] || ![(orderedFrom ?: NSNull.null) isEqual:self.orderedFrom ?: NSNull.null] ||
            ![(orderedTo ?: NSNull.null) isEqual:self.orderedTo ?: NSNull.null] || byOrder != self.sortByOrderDate || ascending != self.dateAscending) { [self loadCatalog]; return; }
        NSUInteger previousCount = self.catalog.count;
        NSString *previousIDFV = self.liveIDFV;
        self.catalogFailed = error != nil && !append;
        if (page) {
            self.catalog = append ? [self.catalog arrayByAddingObjectsFromArray:page[@"items"]] : page[@"items"];
            self.currentBackup = [page[@"currentSnapshot"] count] ? page[@"currentSnapshot"] : nil;
            self.liveIDFV = CanonicalIDFV(page[@"currentIDFV"]);
            self.restorePending = [page[@"restorePending"] boolValue];
            self.recoverySnapshot = page[@"recoverySnapshot"];
            self.nextOffset = [page[@"nextOffset"] unsignedIntegerValue];
            self.hasMore = [page[@"hasMore"] boolValue];
        } else if (!append) { self.catalog = @[]; self.currentBackup = nil; self.recoverySnapshot = nil; self.hasMore = NO; }
        if (error) { self.catalogErrorVisible = YES; self.status.hidden = NO; self.status.text = error.localizedDescription; self.status.textColor = UIColor.systemRedColor; }
        BOOL sameIDFV = previousIDFV == self.liveIDFV || [previousIDFV isEqual:self.liveIDFV];
        if (!append || !sameIDFV) {
            [self.table reloadData];
        } else if (self.catalog.count > previousCount) {
            NSMutableArray<NSIndexPath *> *paths = [NSMutableArray arrayWithCapacity:self.catalog.count - previousCount];
            for (NSUInteger row = previousCount; row < self.catalog.count; ++row)
                [paths addObject:[NSIndexPath indexPathForRow:row inSection:0]];
            [UIView performWithoutAnimation:^{
                [self.table insertRowsAtIndexPaths:paths withRowAnimation:UITableViewRowAnimationNone];
            }];
        }
        [self updateControls];
        if (!append && self.catalog.count) [self.table setContentOffset:CGPointZero animated:NO];
    }];
}
- (NSDictionary *)currentSnapshot { return self.currentBackup; }
- (void)updateControls {
    self.sortButton.enabled = !self.loading && !self.working && ![SHDWOperationCoordinator isRunning];
    self.regionButton.enabled = self.sortButton.enabled;
    self.businessFilterButton.enabled = self.sortButton.enabled;
    self.tableHeight.constant = self.visibleCatalog.count ? self.visibleCatalog.count * 60 + (self.hasMore ? 44 : 0) : 140;
    BOOL busy = self.working || [SHDWOperationCoordinator isRunning];
    ((UIButton *)self.navigationItem.leftBarButtonItem.customView).enabled = !busy;
    BOOL pending = self.restorePending;
    BOOL recoveryActive = [self.liveIDFV isEqual:CanonicalIDFV(self.recoverySnapshot[@"idfv"])];
    BOOL canAct = pending ? (self.recoverySnapshot && SHDWBackupCanRestore(self.recoverySnapshot, recoveryActive)) :
        (self.liveIDFV && SHDWBackupPhoneOwned([self currentSnapshot]));
    self.selector.enabled = !busy && !self.loading;
    self.table.userInteractionEnabled = !busy && (!self.loading || self.loadingMore) && !self.catalogFailed;
    self.action.enabled = self.selected && !self.loading && !self.catalogFailed && !busy && canAct;
    self.action.alpha = self.action.enabled || self.working || self.loading ? 1 : 0.5;
    [self.action setWorking:self.working || (self.loading && !self.loadingMore)];
    if (!self.working) {
        NSString *title = @"Back up current data";
        if (pending) title = SHDWBackupFinalizationOnly(self.recoverySnapshot, recoveryActive) ? @"Finish verification" : @"Retry restore";
        else if ([self currentSnapshot] && ![self.currentBackup[@"activeWithoutBackup"] boolValue]) title = @"Update current backup";
        [self.action setTitle:SHDWText(title) forState:UIControlStateNormal];
        self.action.symbol.image = SHDWSymbol(pending ? @"arrow.counterclockwise" : @"square.and.arrow.up", 20);
    }
    self.table.tableFooterView = self.hasMore ? self.pagingSpinner : [UIView new];
    if (self.loadingMore) [self.pagingSpinner startAnimating]; else [self.pagingSpinner stopAnimating];
    self.listBackground.hidden = self.visibleCatalog.count > 0;
    if (self.loading && !self.listBackground.hidden) [self.listSpinner startAnimating]; else [self.listSpinner stopAnimating];
    self.emptyIcon.hidden = self.loading || self.catalogFailed || self.visibleCatalog.count > 0;
    BOOL filtered = self.searchField.text.length || self.regionFilter.length ||
        self.effectiveBusinessFilter.length || self.orderedFrom || self.orderedTo;
    self.emptyIcon.accessibilityLabel = SHDWText(filtered ? @"No matching backups" : @"No backups yet");
}
- (void)activityChanged { if (self.reloadPending && !self.loading && !self.working && ![SHDWOperationCoordinator isRunning]) [self reloadApplications]; else if (self.queryPending && !self.loading && !self.working && ![SHDWOperationCoordinator isRunning]) [self loadCatalog]; else [self updateControls]; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { (void)tableView; (void)section; return self.visibleCatalog.count; }
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView; NSDictionary *item = self.visibleCatalog[indexPath.row]; UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil]; cell.selectionStyle = UITableViewCellSelectionStyleNone; cell.backgroundColor = UIColor.whiteColor;
    BOOL phoneOwned = SHDWBackupPhoneOwned(item);
    UIImageView *owner = [[UIImageView alloc] initWithImage:SHDWSymbol(phoneOwned ? @"iphone" : @"desktopcomputer", 12)];
    owner.contentMode = UIViewContentModeScaleAspectFit; owner.tintColor = phoneOwned ? SHDWAccent() : UIColor.secondaryLabelColor;
    owner.isAccessibilityElement = YES; owner.accessibilityLabel = SHDWText(phoneOwned ? @"Controlled by phone" : @"Controlled by RV");
    owner.accessibilityIdentifier = [@"backup.owner." stringByAppendingString:item[@"idfv"]];
    [owner.widthAnchor constraintEqualToConstant:12].active = YES; [owner.heightAnchor constraintEqualToConstant:14].active = YES;
    owner.translatesAutoresizingMaskIntoConstraints = NO; [cell.contentView addSubview:owner];
    UIView *regionAnchor = owner;
    NSString *regionIndicator = SHDWBackupRegionIndicator(item);
    if (regionIndicator.length) {
        UILabel *region = [UILabel new]; region.text = regionIndicator; region.font = [UIFont systemFontOfSize:12]; region.textColor = UIColor.secondaryLabelColor;
        region.accessibilityIdentifier = [@"backup.region." stringByAppendingString:item[@"idfv"]];
        [region setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        region.translatesAutoresizingMaskIntoConstraints = NO; [cell.contentView addSubview:region];
        [NSLayoutConstraint activateConstraints:@[[region.leadingAnchor constraintEqualToAnchor:owner.trailingAnchor constant:6], [region.centerYAnchor constraintEqualToAnchor:owner.centerYAnchor]]];
        regionAnchor = region;
    }
    NSMutableArray *nameViews = [NSMutableArray new];
    if ([CanonicalIDFV(item[@"idfv"]) isEqual:self.liveIDFV]) {
        UIImageView *current = [[UIImageView alloc] initWithImage:SHDWSymbol(@"checkmark.circle.fill", 12)]; current.tintColor = SHDWAccent();
        current.contentMode = UIViewContentModeScaleAspectFit; current.isAccessibilityElement = YES; current.accessibilityLabel = SHDWText(@"Current");
        [current.widthAnchor constraintEqualToConstant:12].active = YES; [current.heightAnchor constraintEqualToConstant:14].active = YES;
        [nameViews addObject:current];
    }
    UILabel *title = [UILabel new]; title.text = item[@"title"]; title.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium]; title.textColor = SHDWInk(); [title setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [nameViews addObject:title];
    if ([item[@"deleteLocked"] boolValue]) {
        UIImageView *locked = [[UIImageView alloc] initWithImage:SHDWSymbol(@"lock.fill", 11)]; locked.tintColor = SHDWAccent();
        locked.contentMode = UIViewContentModeScaleAspectFit; locked.isAccessibilityElement = YES; locked.accessibilityLabel = SHDWText(@"Backup locked");
        locked.accessibilityIdentifier = [@"backup.locked." stringByAppendingString:item[@"idfv"]];
        [locked.widthAnchor constraintEqualToConstant:12].active = YES; [locked.heightAnchor constraintEqualToConstant:14].active = YES;
        [nameViews addObject:locked];
    }
    UIStackView *name = [[UIStackView alloc] initWithArrangedSubviews:nameViews]; name.spacing = 5; name.alignment = UIStackViewAlignmentCenter;
    UIImageView *fingerprint = [[UIImageView alloc] initWithImage:SHDWSymbol(@"touchid", 12)]; fingerprint.tintColor = [SHDWAccent() colorWithAlphaComponent:0.65]; fingerprint.contentMode = UIViewContentModeScaleAspectFit;
    UILabel *digest = [UILabel new]; digest.text = Abbreviate(item[@"digest"]); digest.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightRegular]; digest.textColor = UIColor.secondaryLabelColor;
    [digest setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    UILabel *detail = [UILabel new]; detail.font = [UIFont systemFontOfSize:10]; detail.textColor = UIColor.secondaryLabelColor; detail.textAlignment = NSTextAlignmentRight;
    NSString *backupDate = BackupDate(item[@"date"]);
    BOOL activeWithoutBackup = [item[@"activeWithoutBackup"] boolValue];
    BOOL unavailable = [item[@"unavailable"] boolValue];
    NSString *workflow = [@[SHDWBackupStatusBackedUp, SHDWBackupStatusRestored,
        SHDWBackupStatusResetting, SHDWBackupStatusResetCompleted] containsObject:item[@"status"] ?: @""] ? nil : SHDWBackupStatusTitle(item[@"status"]);
    UIImageView *storageIcon = [[UIImageView alloc] initWithImage:SHDWSymbol(@"externaldrive", 10)];
    storageIcon.tintColor = SHDWAccent();
    storageIcon.contentMode = UIViewContentModeScaleAspectFit;
    storageIcon.hidden = !activeWithoutBackup || unavailable;
    UIStackView *details = [[UIStackView alloc] initWithArrangedSubviews:@[storageIcon, detail]];
    details.spacing = 4;
    details.alignment = UIStackViewAlignmentCenter;
    if (unavailable) {
        detail.text = SHDWText(@"Backup unavailable"); detail.textColor = UIColor.systemRedColor;
    } else if (activeWithoutBackup) {
        detail.text = [item[@"date"] isKindOfClass:NSDate.class] ? backupDate : nil;
    } else {
        NSString *size = [NSByteCountFormatter stringFromByteCount:[item[@"size"] longLongValue] countStyle:NSByteCountFormatterCountStyleFile];
        detail.text = [NSString stringWithFormat:@"%@ · %@", backupDate, size];
        if (workflow.length) { detail.numberOfLines = 2; detail.text = [NSString stringWithFormat:@"%@\n%@", workflow, detail.text]; }
    }
    NSString *businessStatus = item[@"businessStatus"] ?: @"unset";
    BOOL hasBusinessStatus = ![businessStatus isEqual:@"unset"];
    NSString *businessTitle = hasBusinessStatus ? SHDWBackupBusinessStatusTitle(businessStatus) : @"";
    UIButton *business = [UIButton buttonWithType:UIButtonTypeCustom];
    [business setTitle:businessTitle forState:UIControlStateNormal];
    UIColor *businessColor = BusinessColor(businessStatus); [business setTitleColor:businessColor forState:UIControlStateNormal];
    business.backgroundColor = UIColor.clearColor;
    business.titleLabel.font = [UIFont systemFontOfSize:10 weight:UIFontWeightRegular];
    business.titleLabel.lineBreakMode = NSLineBreakByClipping;
    business.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
    [business setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    business.enabled = phoneOwned && ![item[@"unavailable"] boolValue] && ![item[@"restorePending"] boolValue];
    business.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", SHDWText(@"Edit business status"), SHDWBackupBusinessStatusTitle(businessStatus)];
    business.accessibilityIdentifier = [@"backup.business." stringByAppendingString:item[@"idfv"]];
    [business addTarget:self action:@selector(showBusiness:) forControlEvents:UIControlEventTouchUpInside];
    BOOL hasOrderDate = [item[@"orderedAt"] isKindOfClass:NSDate.class];
    CGFloat businessWidth = hasBusinessStatus ? ceil([businessTitle sizeWithAttributes:@{NSFontAttributeName:business.titleLabel.font}].width) + 2 : 22;
    UILabel *ordered = [UILabel new]; ordered.text = hasOrderDate ? BackupDate(item[@"orderedAt"]) : @""; ordered.font = [UIFont monospacedDigitSystemFontOfSize:9 weight:UIFontWeightRegular]; ordered.textColor = SHDWAccent(); ordered.textAlignment = NSTextAlignmentRight;
    CGFloat orderedWidth = hasOrderDate ? ceil([ordered.text sizeWithAttributes:@{NSFontAttributeName:ordered.font}].width) + 2 : 0;
    ordered.accessibilityLabel = [NSString stringWithFormat:@"%@: %@", SHDWText(@"Order date"), ordered.text]; ordered.accessibilityIdentifier = [@"backup.ordered-at." stringByAppendingString:item[@"idfv"]];
    UIButton *more = [UIButton buttonWithType:UIButtonTypeSystem]; [more setImage:SHDWSymbol(@"ellipsis", 17) forState:UIControlStateNormal]; more.tintColor = SHDWInk(); more.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", item[@"title"], SHDWText(@"Backup actions")]; more.accessibilityIdentifier = [@"backup.actions." stringByAppendingString:item[@"idfv"]]; [more addTarget:self action:@selector(showActions:) forControlEvents:UIControlEventTouchUpInside];
    for (UIView *view in @[name, fingerprint, digest, details, ordered, business, more]) { view.translatesAutoresizingMaskIntoConstraints = NO; [cell.contentView addSubview:view]; }
    [NSLayoutConstraint activateConstraints:@[[name.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16], [name.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:10], [name.trailingAnchor constraintEqualToAnchor:ordered.leadingAnchor constant:-6], [business.centerYAnchor constraintEqualToAnchor:name.centerYAnchor], [business.widthAnchor constraintEqualToConstant:businessWidth], [business.heightAnchor constraintEqualToConstant:16], [business.trailingAnchor constraintEqualToAnchor:more.leadingAnchor constant:4], [ordered.widthAnchor constraintEqualToConstant:orderedWidth], [ordered.centerYAnchor constraintEqualToAnchor:name.centerYAnchor], [ordered.trailingAnchor constraintEqualToAnchor:business.leadingAnchor constant:hasOrderDate ? -4 : 0], [owner.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16], [owner.centerYAnchor constraintEqualToAnchor:digest.centerYAnchor], [fingerprint.leadingAnchor constraintEqualToAnchor:regionAnchor.trailingAnchor constant:6], [fingerprint.centerYAnchor constraintEqualToAnchor:digest.centerYAnchor], [fingerprint.widthAnchor constraintEqualToConstant:12], [fingerprint.heightAnchor constraintEqualToConstant:12], [digest.leadingAnchor constraintEqualToAnchor:fingerprint.trailingAnchor constant:6], [digest.topAnchor constraintEqualToAnchor:name.bottomAnchor constant:5], [details.leadingAnchor constraintGreaterThanOrEqualToAnchor:digest.trailingAnchor constant:8], [details.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16], [details.centerYAnchor constraintEqualToAnchor:digest.centerYAnchor], [more.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-6], [more.centerYAnchor constraintEqualToAnchor:name.centerYAnchor], [more.widthAnchor constraintEqualToConstant:44], [more.heightAnchor constraintEqualToConstant:32]]]; cell.accessibilityIdentifier = [@"backup.snapshot." stringByAppendingString:item[@"idfv"]]; return cell;
}
- (void)applyUpdatedSnapshot:(NSDictionary *)snapshot {
    NSMutableArray *items = [self.catalog mutableCopy];
    for (NSUInteger i = 0; i < items.count; i++) if ([items[i][@"idfv"] isEqual:snapshot[@"idfv"]]) { items[i] = snapshot; break; }
    self.catalog = items;
    if ([self.currentBackup[@"idfv"] isEqual:snapshot[@"idfv"]]) self.currentBackup = snapshot;
    [self.table reloadData]; [self updateControls];
}
- (void)backupCurrent {
    if (!self.action.enabled) return;
    [self finishSearchEditing]; [self collapseSelector];
    if (self.restorePending) [self showRestore:self.recoverySnapshot];
    else if ([self currentSnapshot]) [self perform:@"backup" request:@{}];
    else [self editMetadata:nil];
}
- (void)editMetadata:(NSDictionary *)snapshot {
    if (self.working || [SHDWOperationCoordinator isRunning]) return;
    SHDWBackupMetadataViewController *editor = [[SHDWBackupMetadataViewController alloc] initWithApplication:self.selected snapshot:snapshot];
    __weak typeof(self) weakSelf = self;
    editor.save = ^(NSDictionary *metadata) { NSMutableDictionary *request = [@{@"metadata":metadata} mutableCopy]; if (snapshot) request[@"idfv"] = snapshot[@"idfv"]; [weakSelf perform:snapshot ? @"edit" : @"backup" request:request]; };
    [self presentViewController:editor animated:YES completion:nil];
}
- (void)editBusiness:(NSDictionary *)snapshot {
    if (self.working || [SHDWOperationCoordinator isRunning] || !SHDWBackupPhoneOwned(snapshot) || [snapshot[@"unavailable"] boolValue] || [snapshot[@"recoverySource"] boolValue]) return;
    [self finishSearchEditing]; [self collapseSelector];
    SHDWBackupBusinessViewController *editor = [[SHDWBackupBusinessViewController alloc] initWithApplication:self.selected snapshot:snapshot];
    __weak typeof(self) weakSelf = self;
    editor.save = ^(NSDictionary *business) { [weakSelf perform:@"editBusiness" request:@{@"idfv":snapshot[@"idfv"], @"business":business}]; };
    [self presentViewController:editor animated:YES completion:nil];
}
- (void)showBusiness:(UIButton *)sender {
    for (NSDictionary *item in self.visibleCatalog)
        if ([sender.accessibilityIdentifier isEqual:[@"backup.business." stringByAppendingString:item[@"idfv"]]]) { [self editBusiness:item]; break; }
}
- (void)showActions:(UIButton *)sender {
    if (self.working || [SHDWOperationCoordinator isRunning]) return;
    NSDictionary *snapshot = nil;
    for (NSDictionary *item in self.visibleCatalog) if ([sender.accessibilityIdentifier isEqual:[@"backup.actions." stringByAppendingString:item[@"idfv"]]]) { snapshot = item; break; }
    if (!snapshot) return;
    [self finishSearchEditing]; [self collapseSelector];
    SHDWBackupActionsViewController *menu = [[SHDWBackupActionsViewController alloc] initWithApplication:self.selected snapshot:snapshot currentIDFV:self.liveIDFV]; __weak typeof(self) weakSelf = self;
    __block NSDictionary *selectedSnapshot = snapshot;
    menu.snapshotChanged = ^(NSDictionary *updated) { selectedSnapshot = updated; [weakSelf applyUpdatedSnapshot:updated]; };
    menu.selection = ^(NSString *action) {
        if ([action isEqual:@"restore"]) [weakSelf showRestore:selectedSnapshot];
        else if ([action isEqual:@"edit"]) [weakSelf editMetadata:selectedSnapshot];
        else if ([action isEqual:@"editBusiness"]) [weakSelf editBusiness:selectedSnapshot];
        else if ([action isEqual:@"recheck"]) [weakSelf perform:@"recheck" request:@{@"idfv":selectedSnapshot[@"idfv"]}];
        else if ([action isEqual:@"delete"]) [weakSelf confirmDelete:selectedSnapshot];
    };
    [self presentViewController:menu animated:YES completion:nil];
}
- (void)confirmDelete:(NSDictionary *)snapshot {
    if ([snapshot[@"deleteLocked"] boolValue]) return;
    SHDWDeleteBackupViewController *controller = [SHDWDeleteBackupViewController new]; controller.application = self.selected; controller.snapshot = snapshot;
    __weak typeof(self) weakSelf = self; controller.confirm = ^{ [weakSelf perform:@"delete" request:@{@"idfv":snapshot[@"idfv"]}]; };
    [self presentViewController:controller animated:YES completion:nil];
}
- (void)showRestore:(NSDictionary *)snapshot {
    BOOL sameIDFV = [self.liveIDFV isEqual:CanonicalIDFV(snapshot[@"idfv"])];
    if (!SHDWBackupCanRestore(snapshot, sameIDFV)) { self.status.hidden = NO; self.status.text = SHDWText(!SHDWBackupPhoneOwned(snapshot) ? @"Controlled by RV" : @"This backup belongs to the current IDFV and cannot be restored."); self.status.textColor = UIColor.secondaryLabelColor; return; }
    SHDWRestoreViewController *controller = [SHDWRestoreViewController new]; controller.application = self.selected; controller.snapshot = snapshot; controller.sameIDFV = sameIDFV; controller.requiresCurrentBackup = self.currentBackup != nil; controller.service = self.service; __weak typeof(self) weakSelf = self; controller.completion = ^{ [weakSelf reloadApplications]; }; [self presentViewController:controller animated:YES completion:nil]; }
- (void)perform:(NSString *)action request:(NSDictionary *)request {
    if (self.working || [SHDWOperationCoordinator isRunning] || !self.service) return;
    self.catalogErrorVisible = NO; self.status.text = nil; self.status.hidden = YES;
    self.working = YES;
    NSString *title = SHDWText([action isEqual:@"recheck"] ? @"Verifying backup" : ([@[@"edit", @"editBusiness"] containsObject:action] ? @"Saving changes" : ([action isEqual:@"delete"] ? @"Deleting backup" : @"Backing up data")));
    [self.action setTitle:title forState:UIControlStateNormal]; [self.action setWorking:YES]; [self collapseSelector]; [self updateControls];
    __weak typeof(self) weakSelf = self;
    [self.service performAction:action request:request progress:^(NSDictionary *event) {
        [weakSelf.action setTitle:ProgressTitle(event) forState:UIControlStateNormal];
    } completion:^(id result, NSError *error) {
        typeof(self) self = weakSelf; if (!self) return; (void)result;
        self.working = NO; [self.action setWorking:NO];
        NSString *message = error ? error.localizedDescription : SHDWText([action isEqual:@"recheck"] ? @"Backup verified" : ([action isEqual:@"delete"] ? @"Backup deleted" : @"Backup saved"));
        self.status.textColor = UIColor.systemRedColor; self.status.text = error.localizedDescription; self.status.hidden = error == nil;
        UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, message);
        self.refreshCatalog = YES; [self loadCatalog];
    }];
}
@end
