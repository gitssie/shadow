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
#import "BackupListCell.h"
#import "../../../../sdk/AppState/SHDWAppStateCatalogQuery.h"

static NSString *const SelectedApplicationKey = @"SelectedApplicationBundleIdentifier";
static NSString *CanonicalIDFV(NSString *value) { return [value isKindOfClass:NSString.class] ? [[NSUUID alloc] initWithUUIDString:value].UUIDString : nil; }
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
@property(nonatomic) BOOL retryStateCheck;
@property(nonatomic, copy) NSString *expectedCurrentIDFV;
@property(nonatomic, copy) NSString *selectedIDFV;
@property(nonatomic, strong) NSError *operationError;
@property(nonatomic) NSUInteger stateGeneration;
@property(nonatomic, strong) UILabel *snapshotName;
@property(nonatomic, strong) UILabel *snapshotDate;
@property(nonatomic) BOOL savePreference;
@end
@implementation SHDWRestoreViewController
- (void)viewDidLoad {
    self.sheetTitle = SHDWText(SHDWBackupFinalizationOnly(self.snapshot, self.sameIDFV) ? @"Finish verification" : @"Restore backup"); self.sheetIcon = [SHDWInstalledApplications iconForApplication:self.application];
    [super viewDidLoad]; self.view.accessibilityIdentifier = @"backup.restore-sheet";
    UIStackView *card = [UIStackView new]; card.axis = UILayoutConstraintAxisVertical; card.spacing = 16; card.backgroundColor = UIColor.whiteColor; card.layer.cornerRadius = 16; card.layoutMarginsRelativeArrangement = YES; card.layoutMargins = UIEdgeInsetsMake(14, 16, 14, 16);
    UILabel *name = [UILabel new]; name.text = self.snapshot[@"title"]; name.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:[UIFont systemFontOfSize:15 weight:UIFontWeightMedium]]; name.adjustsFontForContentSizeCategory = YES; name.textColor = SHDWInk(); name.numberOfLines = 0;
    UILabel *date = [UILabel new]; date.text = SHDWBackupDate(self.snapshot[@"date"]); date.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption1] scaledFontForFont:[UIFont systemFontOfSize:12]]; date.adjustsFontForContentSizeCategory = YES; date.textColor = UIColor.secondaryLabelColor;
    self.snapshotName = name;
    self.snapshotDate = date;
    UIStackView *details = [[UIStackView alloc] initWithArrangedSubviews:@[name, date]]; details.axis = UILayoutConstraintAxisVertical; details.spacing = 4; [card addArrangedSubview:details];
    UILabel *save = [UILabel new]; save.text = SHDWText(@"Back up current data first"); save.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:[UIFont systemFontOfSize:15]]; save.adjustsFontForContentSizeCategory = YES; save.textColor = SHDWInk(); save.numberOfLines = 0;
    self.savePreference = YES;
    self.saveCurrent = [UISwitch new]; self.saveCurrent.onTintColor = SHDWAccent(); self.saveCurrent.on = NO; self.saveCurrent.accessibilityIdentifier = @"backup.restore.save-current"; [self.saveCurrent addTarget:self action:@selector(updateTitle) forControlEvents:UIControlEventValueChanged];
    self.saveCurrent.enabled = NO;
    self.saveRow = [[UIStackView alloc] initWithArrangedSubviews:@[save, self.saveCurrent]]; self.saveRow.spacing = 12; self.saveRow.alignment = UIStackViewAlignmentCenter; [self.saveCurrent setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal]; [card addArrangedSubview:self.saveRow]; self.saveRow.hidden = YES;
    self.hint = [UILabel new]; self.hint.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleFootnote] scaledFontForFont:[UIFont systemFontOfSize:12]]; self.hint.adjustsFontForContentSizeCategory = YES; self.hint.textColor = UIColor.secondaryLabelColor; self.hint.numberOfLines = 0; self.hint.text = SHDWText(@"Preparing restore");
    self.action = [SHDWBackupButton new]; self.action.symbol.image = SHDWSymbol(@"square.and.arrow.down", 20); [self.action.heightAnchor constraintGreaterThanOrEqualToConstant:48].active = YES; self.action.accessibilityIdentifier = @"backup.restore.confirm"; [self.action addTarget:self action:@selector(restore) forControlEvents:UIControlEventTouchUpInside];
    self.status = [UILabel new]; self.status.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleFootnote] scaledFontForFont:[UIFont systemFontOfSize:12]]; self.status.adjustsFontForContentSizeCategory = YES; self.status.numberOfLines = 0; self.status.hidden = YES; self.status.accessibilityIdentifier = @"backup.restore.status";
    for (UIView *view in @[card, self.hint, self.action, self.status]) [self.contentStack addArrangedSubview:view]; self.action.enabled = NO; [self updateTitle];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(enteredForeground:)
                                                name:UIApplicationWillEnterForegroundNotification object:nil];
    [self refreshRecoveryState];
}
- (void)enteredForeground:(NSNotification *)note {
    (void)note;
    if (self.completed || self.modalInPresentation || self.isBeingDismissed) return;
    if (self.saveCurrent.enabled) self.savePreference = self.saveCurrent.on;
    [self refreshRecoveryState];
}
- (void)updateTitle {
    BOOL finalizing = SHDWBackupFinalizationOnly(self.snapshot, self.sameIDFV);
    [self.action setTitle:SHDWText(finalizing ? @"Finish verification" : (self.saveCurrent.on ? @"Back up and restore" : @"Restore backup")) forState:UIControlStateNormal];
    self.action.symbol.image = SHDWSymbol(finalizing ? @"checkmark.shield" : @"square.and.arrow.down", 20);
}
- (void)notifyCompletion {
    void (^completion)(void) = self.completion; self.completion = nil;
    if (completion) completion();
}
- (void)close {
    if (self.isBeingDismissed || (!self.completed && self.service.running)) return;
    [self notifyCompletion];
    [self dismissViewControllerAnimated:YES completion:nil];
}
- (void)applyEnvironment:(NSDictionary *)state {
    NSDictionary *selected = state[@"selectedSnapshot"];
    NSString *current = CanonicalIDFV(state[@"currentIDFV"]);
    self.sameIDFV = [current isEqual:CanonicalIDFV(selected[@"idfv"])];
    self.snapshot = selected;
    self.snapshotName.text = selected[@"title"] ?: selected[@"idfv"] ?: SHDWText(@"Backup unavailable");
    self.snapshotDate.text = SHDWBackupDate(selected[@"date"]);
    self.requiresRecovery = [state[@"restorePending"] boolValue];
    self.requiresCurrentBackup = !current || [state[@"currentSnapshot"] count] > 0;

    BOOL finalizing = SHDWBackupFinalizationOnly(selected, self.sameIDFV);
    self.sheetTitle = SHDWText(finalizing ? @"Finish verification" : @"Restore backup");
    NSString *reason = SHDWBackupRestoreBlockReason(selected, self.sameIDFV);
    if (!self.expectedCurrentIDFV) self.expectedCurrentIDFV = current ?: @"";
    if (![self.expectedCurrentIDFV isEqual:current ?: @""]) {
        self.savePreference = YES;
        reason = @"The current environment changed. Close this window and check Backups.";
    } else if (SHDWBackupNeedsReview(self.operationError) && !self.requiresRecovery) {
        reason = @"Close this window and check the backup before trying again.";
    }
    self.action.enabled = !reason && !self.completed;
    self.saveRow.hidden = !self.action.enabled || self.sameIDFV || self.requiresRecovery;
    self.saveCurrent.on = !self.saveRow.hidden && (self.requiresCurrentBackup || self.savePreference);
    self.saveCurrent.enabled = !self.saveRow.hidden && !self.requiresCurrentBackup;
    NSString *hint = @"The restored fingerprint stays locked.";
    if (finalizing) hint = @"Verify the restored data and finish the interrupted operation.";
    else if (self.requiresRecovery) hint = @"Retry the interrupted restore without backing up partial data.";
    self.hint.text = SHDWText(reason ?: hint);
    [self updateTitle];
}
- (void)refreshRecoveryState {
    self.action.enabled = NO;
    self.saveCurrent.enabled = NO;
    [self.action setWorking:YES];
    __weak typeof(self) weakSelf = self;
    if (!self.selectedIDFV) self.selectedIDFV = self.snapshot[@"idfv"];
    NSUInteger generation = ++self.stateGeneration;
    [self.service loadEnvironmentForIDFV:self.selectedIDFV completion:^(NSDictionary *state, NSError *error) {
        typeof(self) self = weakSelf;
        if (!self || generation != self.stateGeneration) return;
        [self.action setWorking:NO];
        if (error || !state) {
            self.retryStateCheck = YES;
            NSString *message = error.localizedDescription ?: SHDWText(@"Backup unavailable");
            self.hint.hidden = YES;
            self.saveRow.hidden = YES;
            self.status.text = self.operationError ? [NSString stringWithFormat:@"%@\n%@", self.operationError.localizedDescription, message] : message;
            self.status.textColor = UIColor.systemRedColor;
            self.status.hidden = NO;
            self.action.enabled = YES;
            [self.action setTitle:SHDWText(@"Check status") forState:UIControlStateNormal];
        } else {
            self.hint.hidden = NO;
            self.status.text = self.operationError.localizedDescription;
            self.status.hidden = self.operationError == nil;
            self.retryStateCheck = NO;
            [self applyEnvironment:state];
        }
        [self requestSheetLayout];
    }];
}
- (void)restore {
    if (!self.action.enabled || self.completed || self.service.running || [SHDWOperationCoordinator isRunning]) return;
    if (self.retryStateCheck) {
        [self refreshRecoveryState];
        return;
    }
    if (!SHDWBackupCanRestore(self.snapshot, self.sameIDFV)) return;
    self.action.enabled = NO; self.saveCurrent.enabled = NO; self.closeButton.enabled = NO; self.modalInPresentation = YES;
    BOOL finalizing = SHDWBackupFinalizationOnly(self.snapshot, self.sameIDFV);
    if (!self.sameIDFV && !self.requiresRecovery) self.savePreference = self.saveCurrent.on;
    BOOL backupCurrent = !self.sameIDFV && !self.requiresRecovery && (self.requiresCurrentBackup || self.savePreference);
    [self.action setWorking:YES]; [self.action setTitle:SHDWText(finalizing ? @"Verifying backup" : @"Preparing restore") forState:UIControlStateNormal]; self.status.text = nil; self.status.hidden = YES;
    __weak typeof(self) weakSelf = self;
    [self.service performAction:@"restore" request:@{@"idfv": self.snapshot[@"idfv"], @"saveCurrent": backupCurrent ? @YES : @NO} progress:^(NSDictionary *event) {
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
        self.operationError = error;
        self.status.textColor = UIColor.systemRedColor; self.status.hidden = error == nil;
        self.status.text = error.localizedDescription;
        if (error) {
            [self refreshRecoveryState];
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
    UILabel *date = [UILabel new]; date.text = SHDWBackupDate(self.snapshot[@"date"]); date.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption1] scaledFontForFont:[UIFont systemFontOfSize:12]]; date.adjustsFontForContentSizeCategory = YES; date.textColor = UIColor.secondaryLabelColor;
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
@property(nonatomic) BOOL pageVisible;
@property(nonatomic, strong) UIActivityIndicatorView *pagingSpinner;
@end
@implementation SHDWBackupViewController
- (void)viewDidLoad {
    [super viewDidLoad]; self.title = SHDWText(@"Data backups"); self.view.backgroundColor = SHDWBackground(); self.view.accessibilityIdentifier = @"backup.screen";
    self.selector = [SHDWAppSelectorView new]; self.selector.accessibilityIdentifier = @"backup.application-selector"; __weak typeof(self) weakSelf = self;
    self.selector.heightChanged = ^(CGFloat height, BOOL animated) { typeof(self) self = weakSelf; if (!self) return; self.selectorHeight.constant = height; [self.view bringSubviewToFront:self.selector]; if (self.searchOverlay && !self.searchOverlay.hidden) [self.view bringSubviewToFront:self.searchOverlay]; if (animated) [UIView animateWithDuration:0.22 animations:^{ [self.view layoutIfNeeded]; }]; };
    self.selector.selectionChanged = ^(SHDWInstalledApplication *application) { typeof(self) self = weakSelf; if (!self || self.working || [SHDWOperationCoordinator isRunning]) return; [self closeSearch]; self.selected = application; [self showSelection]; };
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
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(activityChanged) name:SHDWOperationDidChangeNotification object:nil]; [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(refreshVisibleApplications) name:UIApplicationWillEnterForegroundNotification object:nil];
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
    [self.searchField resignFirstResponder];
    self.searchOverlay.hidden = YES;
    if (!self.searchField.text.length) return;
    self.searchField.text = @"";
    [self searchChanged];
}
- (void)finishSearchEditing { [self.searchField resignFirstResponder]; }
- (void)searchChanged {
    self.queryPending = YES;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(loadCatalog) object:nil];
    [self performSelector:@selector(loadCatalog) withObject:nil afterDelay:0.2];
}
- (void)dealloc { [NSObject cancelPreviousPerformRequestsWithTarget:self]; [[NSNotificationCenter defaultCenter] removeObserver:self]; }
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.pageVisible = YES;
    [self.navigationController setNavigationBarHidden:NO animated:animated];
    [self reloadApplications];
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    self.pageVisible = NO;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(loadCatalog) object:nil];
}
- (void)refreshVisibleApplications {
    if (self.pageVisible) [self reloadApplications];
}
- (void)collapseSelector { [self.selector setExpanded:NO animated:YES]; }
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldReceiveTouch:(UITouch *)touch { (void)recognizer; return self.selector.expanded && ![touch.view isDescendantOfView:self.selector]; }
- (void)reloadApplications {
    if (!self.pageVisible || self.working || self.loading || [SHDWOperationCoordinator isRunning]) {
        self.reloadPending = YES;
        return;
    }
    self.reloadPending = NO;
    NSSet *registered = [NSSet setWithArray:[[SHDWFingerprintStore sharedStore] registeredBundleIdentifiers]];
    self.applications = [[SHDWInstalledApplications applications] filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(SHDWInstalledApplication *app, NSDictionary *bindings) { (void)bindings; return [registered containsObject:app.bundleIdentifier]; }]];
    NSString *identifier = [NSUserDefaults.standardUserDefaults stringForKey:SelectedApplicationKey]; self.selected = nil;
    for (SHDWInstalledApplication *application in self.applications) if ([application.bundleIdentifier isEqual:identifier]) { self.selected = application; break; }
    if (!self.selected) self.selected = self.applications.firstObject;
    [self showSelection];
}
- (void)showSelection {
    ++self.loadGeneration;
    self.loading = self.loadingMore = self.queryPending = NO;
    NSString *bundle = self.selected.bundleIdentifier;
    if (bundle) [NSUserDefaults.standardUserDefaults setObject:bundle forKey:SelectedApplicationKey];
    [self.selector showApplication:self.selected fingerprint:bundle ? [[SHDWFingerprintStore sharedStore] deviceFingerprintForApplication:bundle] : nil];
    [self.selector showApplications:self.applications selected:self.selected];
    self.selector.hidden = !self.applications.count;
    if (![self.service.bundleIdentifier isEqual:bundle]) {
        self.service = bundle ? [[SHDWBackupService alloc] initWithBundleIdentifier:bundle] : nil;
        self.liveIDFV = nil;
        self.currentBackup = self.recoverySnapshot = nil;
        self.restorePending = self.hasMore = NO;
        self.catalogFailed = self.catalogErrorVisible = NO;
        self.status.text = nil;
        self.status.hidden = YES;
        self.status.textColor = UIColor.secondaryLabelColor;
        self.nextOffset = 0;
        if (self.catalog.count) {
            self.catalog = @[];
            [self.table reloadData];
        }
    }
    [self loadCatalog];
}
- (void)loadCatalog {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(loadCatalog) object:nil];
    if (!self.pageVisible) return;
    if (self.loading || self.working || [SHDWOperationCoordinator isRunning]) { self.queryPending = YES; return; }
    [self requestPage:NO repair:NO];
}
- (void)loadMore {
    if (self.pageVisible && !self.loading && !self.queryPending && self.hasMore && !self.working && ![SHDWOperationCoordinator isRunning]) [self requestPage:YES repair:NO];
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
- (void)offerIndexRepair {
    if (!self.pageVisible || !self.viewIfLoaded.window || self.presentedViewController ||
        self.working || [SHDWOperationCoordinator isRunning]) return;
    NSUInteger generation = self.loadGeneration;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:SHDWText(@"Rebuild backup index?")
        message:SHDWText(@"Rebuilding uses existing backups for all apps. Business status, order dates and business notes stored only in the index may be lost.")
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:SHDWText(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:SHDWText(@"Rebuild index") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        (void)action;
        typeof(self) self = weakSelf;
        if (!self || self.loadGeneration != generation || !self.pageVisible || self.loading ||
            self.working || [SHDWOperationCoordinator isRunning]) return;
        [self requestPage:NO repair:YES];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)requestPage:(BOOL)append repair:(BOOL)repair {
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
    [self updateControls];
    __weak typeof(self) weakSelf = self;
    [self.service loadCatalogForSearch:search region:region businessStatus:business orderedFrom:orderedFrom orderedTo:orderedTo sortByOrderDate:byOrder offset:offset refresh:repair ascending:ascending completion:^(NSDictionary *page, NSError *error) {
        typeof(self) self = weakSelf; if (!self || generation != self.loadGeneration) return;
        self.loading = NO; self.loadingMore = NO;
        if (!self.pageVisible) return;
        if (self.reloadPending && !self.working && ![SHDWOperationCoordinator isRunning]) { [self reloadApplications]; return; }
        if (self.queryPending || ![search isEqualToString:self.searchField.text ?: @""] || ![(region ?: @"") isEqualToString:(self.regionFilter ?: @"")] ||
            ![(business ?: @"") isEqualToString:self.effectiveBusinessFilter ?: @""] || ![(orderedFrom ?: NSNull.null) isEqual:self.orderedFrom ?: NSNull.null] ||
            ![(orderedTo ?: NSNull.null) isEqual:self.orderedTo ?: NSNull.null] || byOrder != self.sortByOrderDate || ascending != self.dateAscending) { [self loadCatalog]; return; }
        NSArray *previousItems = self.catalog;
        NSString *previousIdentity = self.liveIDFV;
        NSUInteger previousCount = previousItems.count;
        if (append && page) {
            BOOL contextChanged = ![(self.liveIDFV ?: @"") isEqual:CanonicalIDFV(page[@"currentIDFV"]) ?: @""] ||
                self.restorePending != [page[@"restorePending"] boolValue] ||
                ![(self.currentBackup ?: @{}) isEqual:page[@"currentSnapshot"]] ||
                ![(self.recoverySnapshot ?: @{}) isEqual:page[@"recoverySnapshot"] ?: @{}];
            if (contextChanged) { [self loadCatalog]; return; }
        }
        self.catalogFailed = error != nil && !append;
        if (page) {
            self.catalog = append ? [self.catalog arrayByAddingObjectsFromArray:page[@"items"]] : page[@"items"];
            self.currentBackup = [page[@"currentSnapshot"] count] ? page[@"currentSnapshot"] : nil;
            self.liveIDFV = CanonicalIDFV(page[@"currentIDFV"]);
            self.restorePending = [page[@"restorePending"] boolValue];
            self.recoverySnapshot = page[@"recoverySnapshot"];
            self.nextOffset = [page[@"nextOffset"] unsignedIntegerValue];
            self.hasMore = [page[@"hasMore"] boolValue];
        } else if (!append) {
            self.catalog = @[];
            self.liveIDFV = nil;
            self.currentBackup = nil;
            self.recoverySnapshot = nil;
            self.restorePending = NO;
            self.hasMore = NO;
        }
        if (error) { self.catalogErrorVisible = YES; self.status.hidden = NO; self.status.text = error.localizedDescription; self.status.textColor = UIColor.systemRedColor; }
        BOOL changed = !append && (![(previousIdentity ?: @"") isEqual:self.liveIDFV ?: @""] ||
                                   ![(previousItems ?: @[]) isEqualToArray:self.catalog ?: @[]]);
        if (!append) {
            if (changed) [self.table reloadData];
        } else if (self.catalog.count > previousCount) {
            NSMutableArray<NSIndexPath *> *paths = [NSMutableArray arrayWithCapacity:self.catalog.count - previousCount];
            for (NSUInteger row = previousCount; row < self.catalog.count; ++row)
                [paths addObject:[NSIndexPath indexPathForRow:row inSection:0]];
            [UIView performWithoutAnimation:^{
                [self.table insertRowsAtIndexPaths:paths withRowAnimation:UITableViewRowAnimationNone];
            }];
        }
        [self updateControls];
        if (changed && self.catalog.count) [self.table setContentOffset:CGPointZero animated:NO];
        if (!repair && [error.userInfo[@"errorCode"] isEqual:@"index_corrupt"]) [self offerIndexRepair];
    }];
}
- (void)updateControls {
    self.sortButton.enabled = !self.loading && !self.working && ![SHDWOperationCoordinator isRunning];
    self.regionButton.enabled = self.sortButton.enabled;
    self.businessFilterButton.enabled = self.sortButton.enabled;
    self.tableHeight.constant = self.catalog.count ? self.catalog.count * 60 + (self.hasMore ? 44 : 0) : 140;
    BOOL busy = self.working || [SHDWOperationCoordinator isRunning];
    ((UIButton *)self.navigationItem.leftBarButtonItem.customView).enabled = !busy;
    BOOL pending = self.restorePending;
    BOOL recoveryActive = [self.liveIDFV isEqual:CanonicalIDFV(self.recoverySnapshot[@"idfv"])];
    BOOL canAct = pending ? (self.recoverySnapshot && SHDWBackupCanRestore(self.recoverySnapshot, recoveryActive)) :
        (self.liveIDFV && SHDWBackupPhoneOwned(self.currentBackup));
    self.selector.enabled = !busy && !self.loading;
    self.table.userInteractionEnabled = !busy && (!self.loading || self.loadingMore) && !self.catalogFailed;
    // Keep scrolling available during paging without letting a row start a conflicting write.
    for (UITableViewCell *cell in self.table.visibleCells) cell.userInteractionEnabled = !self.loading;
    self.action.enabled = self.selected && !self.loading && !self.catalogFailed && !busy && canAct;
    self.action.alpha = self.action.enabled || self.working || self.loading ? 1 : 0.5;
    [self.action setWorking:self.working];
    if (!self.working) {
        NSString *title = @"Back up current data";
        if (pending) title = SHDWBackupFinalizationOnly(self.recoverySnapshot, recoveryActive) ? @"Finish verification" : @"Retry restore";
        else if (self.currentBackup && ![self.currentBackup[@"activeWithoutBackup"] boolValue]) title = @"Update current backup";
        [self.action setTitle:SHDWText(title) forState:UIControlStateNormal];
        self.action.symbol.image = SHDWSymbol(pending ? @"arrow.counterclockwise" : @"square.and.arrow.up", 20);
    }
    if (self.hasMore && self.table.tableFooterView != self.pagingSpinner)
        self.table.tableFooterView = self.pagingSpinner;
    else if (!self.hasMore && self.table.tableFooterView == self.pagingSpinner)
        self.table.tableFooterView = [UIView new];
    if (self.loadingMore) [self.pagingSpinner startAnimating]; else [self.pagingSpinner stopAnimating];
    self.listBackground.hidden = self.catalog.count > 0;
    if (self.loading && !self.listBackground.hidden) [self.listSpinner startAnimating]; else [self.listSpinner stopAnimating];
    self.emptyIcon.hidden = self.loading || self.catalogFailed || self.catalog.count > 0;
    BOOL filtered = self.searchField.text.length || self.regionFilter.length ||
        self.effectiveBusinessFilter.length || self.orderedFrom || self.orderedTo;
    self.emptyIcon.accessibilityLabel = SHDWText(filtered ? @"No matching backups" : @"No backups yet");
}
- (void)activityChanged {
    if (!self.pageVisible) return;
    if (!self.loading && !self.working && ![SHDWOperationCoordinator isRunning]) {
        if (self.reloadPending) { [self reloadApplications]; return; }
        if (self.queryPending) { [self loadCatalog]; return; }
    }
    [self updateControls];
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { (void)tableView; (void)section; return self.catalog.count; }
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSString *identifier = NSStringFromClass(SHDWBackupListCell.class);
    SHDWBackupListCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        cell = [[SHDWBackupListCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:identifier];
        [cell.businessButton addTarget:self action:@selector(showBusiness:) forControlEvents:UIControlEventTouchUpInside];
        [cell.actionsButton addTarget:self action:@selector(showActions:) forControlEvents:UIControlEventTouchUpInside];
    }
    NSDictionary *item = self.catalog[indexPath.row];
    cell.userInteractionEnabled = !self.loading;
    [cell configureWithSnapshot:item current:[CanonicalIDFV(item[@"idfv"]) isEqual:self.liveIDFV]];
    return cell;
}
- (void)backupCurrent {
    if (!self.action.enabled) return;
    [self finishSearchEditing]; [self collapseSelector];
    if (self.restorePending) [self showRestore:self.recoverySnapshot];
    else if (self.currentBackup) [self perform:@"backup" request:@{}];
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
- (NSDictionary *)snapshotForButton:(UIButton *)sender {
    if (!self.pageVisible || self.loading || self.catalogFailed || self.working || [SHDWOperationCoordinator isRunning]) return nil;
    for (SHDWBackupListCell *cell in self.table.visibleCells) {
        if (sender != cell.businessButton && sender != cell.actionsButton) continue;
        NSIndexPath *path = [self.table indexPathForCell:cell];
        if (!path || (NSUInteger)path.row >= self.catalog.count) return nil;
        NSDictionary *item = self.catalog[path.row];
        return [cell.snapshot isEqual:item] ? item : nil;
    }
    return nil;
}
- (void)showBusiness:(UIButton *)sender {
    NSDictionary *snapshot = [self snapshotForButton:sender];
    if (snapshot) [self editBusiness:snapshot];
}
- (void)showActions:(UIButton *)sender {
    NSDictionary *snapshot = [self snapshotForButton:sender];
    if (!snapshot) return;
    [self finishSearchEditing]; [self collapseSelector];
    SHDWBackupActionsViewController *menu = [[SHDWBackupActionsViewController alloc] initWithApplication:self.selected snapshot:snapshot currentIDFV:self.liveIDFV]; __weak typeof(self) weakSelf = self;
    NSDictionary *selectedSnapshot = snapshot;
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
    if (!SHDWBackupCanDelete(snapshot)) return;
    SHDWDeleteBackupViewController *controller = [SHDWDeleteBackupViewController new]; controller.application = self.selected; controller.snapshot = snapshot;
    __weak typeof(self) weakSelf = self; controller.confirm = ^{ [weakSelf perform:@"delete" request:@{@"idfv":snapshot[@"idfv"]}]; };
    [self presentViewController:controller animated:YES completion:nil];
}
- (void)showRestore:(NSDictionary *)snapshot {
    BOOL sameIDFV = [self.liveIDFV isEqual:CanonicalIDFV(snapshot[@"idfv"])];
    NSString *reason = SHDWBackupRestoreBlockReason(snapshot, sameIDFV);
    if (reason) {
        self.status.hidden = NO;
        self.status.text = SHDWText(reason);
        self.status.textColor = UIColor.secondaryLabelColor;
        return;
    }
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
        if (!self.pageVisible) return;
        if (self.reloadPending) [self reloadApplications];
        else [self loadCatalog];
    }];
}
@end
