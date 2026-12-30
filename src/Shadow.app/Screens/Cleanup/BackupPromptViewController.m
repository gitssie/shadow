#import "BackupPromptViewController.h"
#import "CleanupRow.h"
#import "Services/BackupService.h"
#import "Services/InstalledApplications.h"
#import "Services/OperationCoordinator.h"
#import "Services/BackupPolicy.h"
#import "Appearance/Theme.h"
#import <Shadow/Fingerprint.h>

@interface SHDWBackupPromptViewController ()
@property(nonatomic, strong) SHDWInstalledApplication *application;
@property(nonatomic, strong) SHDWBackupService *service;
@property(nonatomic, strong) UILabel *message;
@property(nonatomic, strong) UILabel *actionTitle;
@property(nonatomic, strong) UIImageView *actionIcon;
@property(nonatomic, strong) UIButton *action;
@property(nonatomic, strong) UIButton *direct;
@property(nonatomic) BOOL working;
@property(nonatomic) BOOL finishing;
@property(nonatomic) BOOL checkingEnvironment;
@property(nonatomic) BOOL canDiscard;
@property(nonatomic, copy) NSString *currentIDFV;
@property(nonatomic) BOOL retryCheck;
@property(nonatomic) BOOL blocked;
@property(nonatomic) BOOL cleanupCompleted;
@property(nonatomic, strong) NSError *operationError;
@property(nonatomic, strong) UIStackView *progressCard;
@property(nonatomic, copy) NSArray<SHDWCleanupRow *> *progressRows;
@property(nonatomic) NSUInteger activeProgressIndex;
@end

@implementation SHDWBackupPromptViewController
- (instancetype)initWithApplication:(SHDWInstalledApplication *)application service:(SHDWBackupService *)service {
    if ((self = [super initWithNibName:nil bundle:nil])) { self.application = application; self.service = service; }
    return self;
}
- (void)viewDidLoad {
    self.sheetTitle = SHDWText(@"Back up before cleaning?"); self.sheetIcon = [SHDWInstalledApplications iconForApplication:self.application];
    [super viewDidLoad]; self.view.accessibilityIdentifier = @"cleanup.backup-prompt"; self.closeButton.accessibilityIdentifier = @"cleanup.backup-close";
    self.message = [UILabel new]; self.message.text = SHDWText(@"Cleaning removes current app data. Back up first to keep it."); self.message.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleFootnote] scaledFontForFont:[UIFont systemFontOfSize:13]]; self.message.adjustsFontForContentSizeCategory = YES; self.message.numberOfLines = 0; self.message.textColor = UIColor.secondaryLabelColor;
    self.action = [UIButton new]; self.action.backgroundColor = SHDWAccent(); self.action.layer.cornerRadius = 14; self.action.accessibilityIdentifier = @"cleanup.backup-start"; self.action.accessibilityLabel = SHDWText(@"Backup and clean"); [self.action addTarget:self action:@selector(backup) forControlEvents:UIControlEventTouchUpInside];
    self.actionTitle = [UILabel new]; self.actionTitle.text = SHDWText(@"Backup and clean"); self.actionTitle.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleHeadline] scaledFontForFont:[UIFont systemFontOfSize:16 weight:UIFontWeightSemibold]]; self.actionTitle.adjustsFontForContentSizeCategory = YES; self.actionTitle.textColor = UIColor.whiteColor; self.actionTitle.numberOfLines = 0; self.actionTitle.textAlignment = NSTextAlignmentCenter;
    self.actionIcon = [[UIImageView alloc] initWithImage:SHDWSymbol(@"archivebox", 20)]; self.actionIcon.tintColor = UIColor.whiteColor; self.actionIcon.contentMode = UIViewContentModeScaleAspectFit;
    UIStackView *actionContent = [[UIStackView alloc] initWithArrangedSubviews:@[self.actionIcon, self.actionTitle]]; actionContent.spacing = 8; actionContent.alignment = UIStackViewAlignmentCenter; actionContent.userInteractionEnabled = NO; actionContent.accessibilityElementsHidden = YES;
    self.direct = [UIButton buttonWithType:UIButtonTypeCustom]; self.direct.accessibilityLabel = SHDWText(@"Clean directly"); self.direct.accessibilityIdentifier = @"cleanup.backup-skip"; [self.direct addTarget:self action:@selector(continueToCleanup) forControlEvents:UIControlEventTouchUpInside];
    UIImageView *directIcon = [[UIImageView alloc] initWithImage:SHDWSymbol(@"sparkles", 20)]; directIcon.tintColor = SHDWAccent(); directIcon.contentMode = UIViewContentModeScaleAspectFit;
    UILabel *directTitle = [UILabel new]; directTitle.text = SHDWText(@"Clean directly"); directTitle.textColor = SHDWAccent(); directTitle.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:[UIFont systemFontOfSize:15]]; directTitle.adjustsFontForContentSizeCategory = YES; directTitle.numberOfLines = 0;
    UIStackView *directContent = [[UIStackView alloc] initWithArrangedSubviews:@[directIcon, directTitle]]; directContent.spacing = 8; directContent.alignment = UIStackViewAlignmentCenter; directContent.userInteractionEnabled = NO; directContent.accessibilityElementsHidden = YES; directContent.translatesAutoresizingMaskIntoConstraints = NO; [self.direct addSubview:directContent];
    [NSLayoutConstraint activateConstraints:@[[self.actionIcon.widthAnchor constraintEqualToConstant:20], [self.actionIcon.heightAnchor constraintEqualToConstant:20], [directIcon.widthAnchor constraintEqualToConstant:20], [directIcon.heightAnchor constraintEqualToConstant:20], [directContent.centerXAnchor constraintEqualToAnchor:self.direct.centerXAnchor], [directContent.centerYAnchor constraintEqualToAnchor:self.direct.centerYAnchor], [directContent.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.direct.leadingAnchor constant:16], [directContent.trailingAnchor constraintLessThanOrEqualToAnchor:self.direct.trailingAnchor constant:-16], [directContent.topAnchor constraintGreaterThanOrEqualToAnchor:self.direct.topAnchor constant:10], [directContent.bottomAnchor constraintLessThanOrEqualToAnchor:self.direct.bottomAnchor constant:-10]]];
    [self.contentStack setCustomSpacing:8 afterView:self.contentStack.arrangedSubviews.firstObject];
    self.progressCard = [UIStackView new]; self.progressCard.axis = UILayoutConstraintAxisVertical;
    self.progressCard.backgroundColor = UIColor.whiteColor; self.progressCard.layer.cornerRadius = 16; self.progressCard.clipsToBounds = YES; self.progressCard.hidden = YES;
    NSArray *steps = @[@"stop", @"backup", @"preferences", @"files", @"web", @"keychain", @"fingerprint", @"verify"];
    NSArray *titles = @[@"Waiting for app to close", @"Back up current data", @"Preferences and caches", @"Application data", @"Web data", @"Keychain", @"Refresh fingerprint", @"Verify cleanup"];
    NSArray *symbols = @[@"app", @"archivebox", @"slider.horizontal.3", @"doc.text", @"globe", @"key", @"touchid", @"checkmark.shield"];
    NSMutableArray *rows = [NSMutableArray new];
    for (NSUInteger i = 0; i < steps.count; i++) {
        SHDWCleanupRow *row = [[SHDWCleanupRow alloc] initWithStep:steps[i] title:titles[i] symbol:symbols[i]];
        row.progressOnly = YES; row.selectedForCleanup = NO; row.enabled = NO;
        [row showState:@"pending" message:nil];
        [self.progressCard addArrangedSubview:row]; [rows addObject:row];
    }
    self.progressRows = rows;
    for (UIView *view in @[self.message, self.progressCard, self.action, self.direct]) [self.contentStack addArrangedSubview:view];
    [self.contentStack setCustomSpacing:16 afterView:self.message]; [self.contentStack setCustomSpacing:6 afterView:self.action];
    actionContent.translatesAutoresizingMaskIntoConstraints = NO; [self.action addSubview:actionContent];
    [NSLayoutConstraint activateConstraints:@[[self.action.heightAnchor constraintGreaterThanOrEqualToConstant:48], [actionContent.centerXAnchor constraintEqualToAnchor:self.action.centerXAnchor], [actionContent.centerYAnchor constraintEqualToAnchor:self.action.centerYAnchor], [actionContent.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.action.leadingAnchor constant:16], [actionContent.trailingAnchor constraintLessThanOrEqualToAnchor:self.action.trailingAnchor constant:-16], [actionContent.topAnchor constraintGreaterThanOrEqualToAnchor:self.action.topAnchor constant:12], [actionContent.bottomAnchor constraintLessThanOrEqualToAnchor:self.action.bottomAnchor constant:-12], [self.direct.heightAnchor constraintGreaterThanOrEqualToConstant:44]]];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(refreshEnvironment) name:UIApplicationWillEnterForegroundNotification object:nil];
    [self refreshEnvironment];
}
- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; }
- (void)updateControls {
    BOOL idle = !self.working && !self.finishing && !self.checkingEnvironment;
    BOOL closeOnly = self.cleanupCompleted || self.blocked;
    self.action.enabled = idle && (closeOnly || self.retryCheck || self.currentIDFV.length);
    self.direct.enabled = idle && !closeOnly && !self.retryCheck && self.canDiscard && !self.operationError;
    self.action.alpha = self.action.enabled ? 1 : 0.7;
    self.direct.alpha = self.direct.enabled ? 1 : 0.35;
    NSString *title = @"Backup and clean";
    if (self.cleanupCompleted) title = @"Done";
    else if (self.checkingEnvironment || self.retryCheck) title = @"Check status";
    else if (self.blocked) title = @"Close";
    else if (self.operationError) title = @"Try again";
    [self setActionLabel:title];
    self.actionIcon.hidden = self.working || self.checkingEnvironment || self.operationError || self.retryCheck || self.blocked;
}
- (void)refreshEnvironment {
    if (self.cleanupCompleted || self.working || self.finishing || self.checkingEnvironment || self.blocked) return;
    self.checkingEnvironment = YES;
    self.canDiscard = NO;
    [self updateControls];
    __weak typeof(self) weakSelf = self;
    [self.service loadEnvironmentForIDFV:nil completion:^(NSDictionary *state, NSError *error) {
        typeof(self) self = weakSelf;
        if (!self || self.finishing) return;
        self.checkingEnvironment = NO;
        self.retryCheck = error != nil || !state;
        NSString *message;
        if (self.retryCheck) {
            message = error.localizedDescription ?: SHDWText(@"Backup unavailable");
        } else {
            // Keep the identity the user saw, including the empty initial environment.
            if (!self.currentIDFV) self.currentIDFV = state[@"currentIDFV"];
            NSString *reason = SHDWBackupPromptBlockReason(state, self.currentIDFV, self.operationError);
            if (!reason && !self.operationError) {
                BOOL hasProfile = !self.currentIDFV.length &&
                    [[SHDWFingerprintStore sharedStore] profileForBundleIdentifier:self.application.bundleIdentifier].count > 0;
                self.canDiscard = SHDWBackupCanCleanDirectly(state, hasProfile);
                if (hasProfile) reason = @"The application has no valid fingerprint.";
            }
            self.blocked = reason != nil;
            message = reason ? SHDWText(reason) : SHDWText(@"Cleaning removes current app data. Back up first to keep it.");
        }
        if (self.operationError) {
            NSString *failure = self.operationError.localizedDescription;
            message = (self.retryCheck || self.blocked) ? [NSString stringWithFormat:@"%@\n%@", failure, message] : failure;
        }
        self.message.hidden = !self.retryCheck && !self.blocked && self.operationError && !self.progressCard.hidden;
        self.message.textColor = (self.retryCheck || self.blocked || self.operationError) ? UIColor.systemRedColor : UIColor.secondaryLabelColor;
        self.message.text = message;
        [self updateControls];
        [self requestSheetLayout];
    }];
}
- (void)setWorking:(BOOL)working {
    _working = working; self.modalInPresentation = working || self.cleanupCompleted; self.closeButton.enabled = !working; [self updateControls];
    self.closeButton.alpha = working ? 0.45 : 1;
}
- (void)setActionLabel:(NSString *)title {
    self.actionTitle.text = SHDWText(title);
    self.action.accessibilityLabel = self.actionTitle.text;
}
- (NSUInteger)indexForProgressStep:(NSString *)step {
    return [self.progressRows indexOfObjectPassingTest:^BOOL(SHDWCleanupRow *row, NSUInteger index, BOOL *stop) {
        (void)index; (void)stop; return [row.step isEqual:step];
    }];
}
- (void)showProgressStep:(NSString *)step {
    NSUInteger next = [self indexForProgressStep:step];
    if (next == NSNotFound || (self.activeProgressIndex != NSNotFound && next <= self.activeProgressIndex)) return;
    if (self.activeProgressIndex != NSNotFound)
        [self.progressRows[self.activeProgressIndex] showState:@"completed" message:nil];
    self.activeProgressIndex = next;
    SHDWCleanupRow *row = self.progressRows[next];
    [row showState:@"running" message:nil];
    [self requestSheetLayout];
    [self.presentationController.containerView layoutIfNeeded];
    [self scrollToView:row animated:NO];
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, row.titleLabel.text);
}
- (void)backup {
    if (!self.action.enabled || self.working || self.finishing || self.checkingEnvironment) return;
    if (self.cleanupCompleted || self.blocked) { [self close]; return; }
    if (self.retryCheck) { [self refreshEnvironment]; return; }
    if (!self.currentIDFV.length || [SHDWOperationCoordinator isRunning]) return;
    [self startBackupAndClean];
}
- (void)startBackupAndClean {
    self.operationError = nil;
    self.working = YES; self.message.textColor = UIColor.secondaryLabelColor; self.message.hidden = YES;
    self.direct.hidden = YES; self.progressCard.hidden = NO;
    self.sheetTitle = SHDWText(@"Backup and clean");
    self.activeProgressIndex = NSNotFound;
    for (SHDWCleanupRow *row in self.progressRows) [row showState:@"pending" message:nil];
    [self requestSheetLayout];
    __weak typeof(self) weakSelf = self;
    [self.service performAction:@"backupAndReset" request:@{@"idfv":self.currentIDFV} progress:^(NSDictionary *event) {
        typeof(self) self = weakSelf; if (!self) return;
        NSString *stage = event[@"stage"] ?: @"";
        if ([event[@"phase"] isEqual:@"reset"]) [self showProgressStep:stage];
        else if ([event[@"phase"] isEqual:@"backup"]) [self showProgressStep:[stage isEqual:@"stop"] ? @"stop" : @"backup"];
    } completion:^(id result, NSError *error) {
        (void)result; typeof(self) self = weakSelf; if (!self) return;
        self.cleanupCompleted = error == nil;
        self.operationError = error;
        self.working = NO;
        if (error) {
            NSString *step = error.userInfo[@"step"];
            NSUInteger index = [self indexForProgressStep:step];
            if (index == NSNotFound) index = self.activeProgressIndex;
            if (self.activeProgressIndex != NSNotFound && index > self.activeProgressIndex)
                [self.progressRows[self.activeProgressIndex] showState:@"completed" message:nil];
            SHDWCleanupRow *failedRow = index == NSNotFound ? nil : self.progressRows[index];
            if (failedRow) {
                [failedRow showState:@"failed" message:error.localizedDescription];
            } else {
                self.progressCard.hidden = YES;
                self.message.hidden = NO;
                self.message.textColor = UIColor.systemRedColor;
                self.message.text = error.localizedDescription;
            }
            [self refreshEnvironment];
            [self requestSheetLayout];
            [self.presentationController.containerView layoutIfNeeded];
            [self scrollToView:failedRow ?: self.message animated:!UIAccessibilityIsReduceMotionEnabled()];
            UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, error.localizedDescription);
        } else {
            for (SHDWCleanupRow *row in self.progressRows) [row showState:@"completed" message:nil];
            self.actionIcon.image = SHDWSymbol(@"checkmark.circle", 20);
            [self requestSheetLayout];
            [self.presentationController.containerView layoutIfNeeded];
            [self scrollToView:self.action animated:NO];
            UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, SHDWText(@"Backup and cleanup complete"));
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                typeof(self) self = weakSelf;
                if (self.cleanupCompleted && self.presentingViewController.presentedViewController == self && !self.isBeingDismissed)
                    [self close];
            });
        }
    }];
}
- (void)continueToCleanup {
    if (!self.direct.enabled || self.working || self.finishing || [SHDWOperationCoordinator isRunning]) return;
    self.finishing = YES;
    [self updateControls];
    self.closeButton.enabled = NO;
    [self dismissViewControllerAnimated:YES completion:self.openDirectCleanup];
}
- (void)close {
    if (self.working || self.finishing || self.isBeingDismissed) return;
    self.finishing = YES;
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end
