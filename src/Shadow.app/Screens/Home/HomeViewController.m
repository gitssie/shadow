#import "HomeViewController.h"
#import "Screens/Cleanup/CleanupViewController.h"
#import "Screens/Cleanup/BackupPromptViewController.h"
#import "Screens/Applications/AppSelectionViewController.h"
#import "Screens/Fingerprint/FingerprintDetailViewController.h"
#import "Services/InstalledApplications.h"
#import "Services/BackupService.h"
#import "Services/IPSwitchService.h"
#import "IPSwitchDialogViewController.h"
#import "Services/OperationCoordinator.h"
#import "Views/AppSelectorView.h"
#import "Views/FingerprintActionControl.h"
#import "Views/FingerprintSummaryView.h"
#import "Appearance/Theme.h"
#import <Shadow/Fingerprint.h>
#import <Shadow/FingerprintConfiguration.h>
#import <Shadow/FingerprintGPS.h>
static NSString *const SHDWSelectedApplicationKey = @"SelectedApplicationBundleIdentifier";
@interface SHDWHomeViewController () <UIGestureRecognizerDelegate>
@property(nonatomic, strong) SHDWAppSelectorView *selector;
@property(nonatomic, strong) SHDWFingerprintActionControl *refreshControl;
@property(nonatomic, strong) UILabel *backupName;
@property(nonatomic, strong) UIStackView *backupCaption;
@property(nonatomic, strong) NSLayoutConstraint *refreshCenter;
@property(nonatomic, strong) SHDWBackupService *captionQuery;
@property(nonatomic, copy) NSString *captionBundle;
@property(nonatomic, copy) NSString *captionIDFV;
@property(nonatomic, strong) SHDWFingerprintSummaryView *summary;
@property(nonatomic, strong) UIButton *addButton;
@property(nonatomic, strong) UIButton *ipSwitchButton;
@property(nonatomic, strong) UIButton *manageButton;
@property(nonatomic, strong) UIButton *lockButton;
@property(nonatomic, strong) NSLayoutConstraint *selectorHeight;
@property(nonatomic, copy) NSArray<SHDWInstalledApplication *> *applications;
@property(nonatomic, copy) NSArray<SHDWInstalledApplication *> *registered;
@property(nonatomic, strong) SHDWInstalledApplication *selected;
@property(nonatomic, strong) dispatch_queue_t operationQueue;
@property(nonatomic) BOOL busy;
@property(nonatomic) BOOL refreshingGPS;
@property(nonatomic, copy) NSString *highlightedGPSIdentifier;
@property(nonatomic) NSUInteger gpsHighlightGeneration;
@property(nonatomic, strong) SHDWBackupService *cleanupBackupService;
@end
@implementation SHDWHomeViewController
- (void)viewDidLoad {
    [super viewDidLoad]; self.view.backgroundColor = SHDWBackground(); self.operationQueue = dispatch_queue_create("me.jjolano.shadow.manager.operations", DISPATCH_QUEUE_SERIAL);
    self.selector = [SHDWAppSelectorView new];
    __weak typeof(self) weakSelf = self;
    self.selector.heightChanged = ^(CGFloat height, BOOL animated) { typeof(self) self = weakSelf; if (!self) return; self.selectorHeight.constant = height; [self.view bringSubviewToFront:self.selector]; if (animated) [UIView animateWithDuration:0.22 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionCurveEaseInOut animations:^{ [self.view layoutIfNeeded]; } completion:nil]; else [self.view layoutIfNeeded]; };
    self.selector.selectionChanged = ^(SHDWInstalledApplication *app) { typeof(self) self = weakSelf; if (!self || self.busy || [SHDWOperationCoordinator isRunning]) return; self.selected = app; [self.refreshControl setWorking:NO]; [self renderSelection]; };
    self.refreshControl = [SHDWFingerprintActionControl new]; [self.refreshControl addTarget:self action:@selector(refreshFingerprint) forControlEvents:UIControlEventTouchUpInside];
    self.summary = [SHDWFingerprintSummaryView new]; self.summary.cleanupTapped = ^{ [weakSelf showCleanup]; }; [self.summary addTarget:self action:@selector(showDetails) forControlEvents:UIControlEventTouchUpInside];
    self.summary.gpsTapped = ^{ [weakSelf refreshGPS]; };
    UIImageView *mark = [[UIImageView alloc] initWithImage:SHDWSymbol(@"touchid", 30)]; mark.tintColor = SHDWAccent(); mark.contentMode = UIViewContentModeScaleAspectFit; mark.accessibilityIdentifier = @"home.fingerprint-logo";
    self.ipSwitchButton = [UIButton buttonWithType:UIButtonTypeSystem]; self.ipSwitchButton.tintColor = SHDWAccent();
    [self.ipSwitchButton setImage:SHDWIPSwitchSymbol(20) forState:UIControlStateNormal];
    [self.ipSwitchButton addTarget:self action:@selector(chooseIPSwitch) forControlEvents:UIControlEventTouchUpInside]; self.ipSwitchButton.accessibilityIdentifier = @"home.switch-ip"; self.ipSwitchButton.accessibilityLabel = SHDWText(@"Switch IP");
    UIStackView *brand = [[UIStackView alloc] initWithArrangedSubviews:@[mark, self.ipSwitchButton]]; brand.alignment = UIStackViewAlignmentCenter; brand.spacing = 8;
    self.manageButton = [UIButton buttonWithType:UIButtonTypeSystem]; self.manageButton.tintColor = SHDWAccent(); [self.manageButton setImage:SHDWSymbol(@"plus", 17) forState:UIControlStateNormal]; [self.manageButton addTarget:self action:@selector(manageApplications) forControlEvents:UIControlEventTouchUpInside]; self.manageButton.accessibilityLabel = SHDWText(@"Applications"); self.manageButton.accessibilityIdentifier = @"home.manage-applications";
    self.lockButton = [UIButton buttonWithType:UIButtonTypeCustom]; self.lockButton.tintColor = SHDWAccent(); [self.lockButton addTarget:self action:@selector(lockFingerprint) forControlEvents:UIControlEventTouchUpInside]; self.lockButton.accessibilityIdentifier = @"home.lock-fingerprint";
    self.addButton = [UIButton buttonWithType:UIButtonTypeSystem]; [self.addButton setTitle:SHDWText(@"Add application") forState:UIControlStateNormal]; [self.addButton setImage:SHDWSymbol(@"plus.circle.fill", 22) forState:UIControlStateNormal]; self.addButton.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline]; self.addButton.backgroundColor = UIColor.whiteColor; self.addButton.layer.cornerRadius = 16; [self.addButton addTarget:self action:@selector(manageApplications) forControlEvents:UIControlEventTouchUpInside]; self.addButton.accessibilityIdentifier = @"home.add-application";
    UIView *operationRegion = [UIView new]; operationRegion.userInteractionEnabled = YES;
    for (UIView *view in @[brand, self.manageButton, self.lockButton, self.selector, operationRegion, self.summary, self.addButton]) { view.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:view]; }
    self.refreshControl.translatesAutoresizingMaskIntoConstraints = NO; [operationRegion addSubview:self.refreshControl];
    UIView *dot = [UIView new];
    dot.backgroundColor = SHDWAccent();
    dot.layer.cornerRadius = 3;
    self.backupName = [UILabel new];
    self.backupName.font = [UIFont systemFontOfSize:14 weight:UIFontWeightRegular];
    self.backupName.textColor = UIColor.secondaryLabelColor;
    self.backupName.lineBreakMode = NSLineBreakByTruncatingTail;
    self.backupName.accessibilityIdentifier = @"home.active-backup";
    self.backupCaption = [[UIStackView alloc] initWithArrangedSubviews:@[dot, self.backupName]];
    self.backupCaption.alignment = UIStackViewAlignmentCenter;
    self.backupCaption.spacing = 8;
    self.backupCaption.hidden = YES;
    self.backupCaption.translatesAutoresizingMaskIntoConstraints = NO;
    [operationRegion addSubview:self.backupCaption];
    self.refreshCenter = [self.refreshControl.centerYAnchor constraintEqualToAnchor:operationRegion.centerYAnchor constant:-12];
    self.refreshCenter.priority = UILayoutPriorityRequired - 1;
    [NSLayoutConstraint activateConstraints:@[
        [dot.widthAnchor constraintEqualToConstant:6], [dot.heightAnchor constraintEqualToConstant:6],
        [self.backupCaption.centerXAnchor constraintEqualToAnchor:operationRegion.centerXAnchor],
        [self.backupCaption.topAnchor constraintEqualToAnchor:self.refreshControl.bottomAnchor constant:22],
        [self.backupCaption.widthAnchor constraintLessThanOrEqualToAnchor:operationRegion.widthAnchor constant:-40],
    ]];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    self.selectorHeight = [self.selector.heightAnchor constraintEqualToConstant:70]; self.selectorHeight.active = YES;
    [NSLayoutConstraint activateConstraints:@[
        [brand.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:22], [brand.topAnchor constraintEqualToAnchor:safe.topAnchor constant:20], [brand.heightAnchor constraintEqualToConstant:44], [mark.widthAnchor constraintEqualToConstant:30], [self.ipSwitchButton.widthAnchor constraintEqualToConstant:44], [self.ipSwitchButton.heightAnchor constraintEqualToConstant:44],
        [self.manageButton.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16], [self.manageButton.centerYAnchor constraintEqualToAnchor:brand.centerYAnchor], [self.manageButton.widthAnchor constraintEqualToConstant:44], [self.manageButton.heightAnchor constraintEqualToConstant:44], [brand.trailingAnchor constraintLessThanOrEqualToAnchor:self.lockButton.leadingAnchor constant:-8], [self.lockButton.trailingAnchor constraintEqualToAnchor:self.manageButton.leadingAnchor constant:-8], [self.lockButton.centerYAnchor constraintEqualToAnchor:brand.centerYAnchor], [self.lockButton.widthAnchor constraintEqualToConstant:44], [self.lockButton.heightAnchor constraintEqualToConstant:44],
        [self.selector.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16], [self.selector.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16], [self.selector.topAnchor constraintEqualToAnchor:brand.bottomAnchor constant:20], [self.selector.heightAnchor constraintGreaterThanOrEqualToConstant:70],
        [self.summary.leadingAnchor constraintEqualToAnchor:self.selector.leadingAnchor], [self.summary.trailingAnchor constraintEqualToAnchor:self.selector.trailingAnchor], [self.summary.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-20], [self.summary.heightAnchor constraintGreaterThanOrEqualToConstant:76],
        [operationRegion.topAnchor constraintEqualToAnchor:self.selector.topAnchor constant:86], [operationRegion.bottomAnchor constraintEqualToAnchor:self.summary.topAnchor constant:-20], [operationRegion.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor], [operationRegion.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [self.refreshControl.centerXAnchor constraintEqualToAnchor:operationRegion.centerXAnchor], self.refreshCenter, [self.refreshControl.widthAnchor constraintEqualToConstant:160], [self.refreshControl.heightAnchor constraintEqualToAnchor:self.refreshControl.widthAnchor], [self.refreshControl.topAnchor constraintGreaterThanOrEqualToAnchor:operationRegion.topAnchor], [self.refreshControl.bottomAnchor constraintLessThanOrEqualToAnchor:operationRegion.bottomAnchor],
        [self.addButton.heightAnchor constraintGreaterThanOrEqualToConstant:56], [self.addButton.widthAnchor constraintGreaterThanOrEqualToConstant:200], [self.addButton.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor], [self.addButton.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor], [self.addButton.leadingAnchor constraintGreaterThanOrEqualToAnchor:safe.leadingAnchor constant:24], [self.addButton.trailingAnchor constraintLessThanOrEqualToAnchor:safe.trailingAnchor constant:-24]
    ]];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(reloadApplications) name:UIApplicationWillEnterForegroundNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(activityChanged) name:SHDWOperationDidChangeNotification object:nil];
    UITapGestureRecognizer *outsideTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dismissApplicationSelector)]; outsideTap.delegate = self; outsideTap.cancelsTouchesInView = NO; [self.view addGestureRecognizer:outsideTap];
}
- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; }
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [self.navigationController setNavigationBarHidden:YES animated:animated]; if (self.isViewLoaded && !self.busy) [self reloadApplications]; }
- (void)viewWillDisappear:(BOOL)animated { [super viewWillDisappear:animated]; [self.navigationController setNavigationBarHidden:NO animated:animated]; }
- (void)reloadApplications {
    if (self.busy) return;
    self.applications = [SHDWInstalledApplications applications]; NSSet *identifiers = [NSSet setWithArray:[[SHDWFingerprintStore sharedStore] registeredBundleIdentifiers]];
    self.registered = [self.applications filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(SHDWInstalledApplication *app, NSDictionary *bindings) { (void)bindings; return [identifiers containsObject:app.bundleIdentifier]; }]];
    NSString *selectedID = [NSUserDefaults.standardUserDefaults stringForKey:SHDWSelectedApplicationKey] ?: self.selected.bundleIdentifier; self.selected = nil;
    for (SHDWInstalledApplication *app in self.registered) if ([app.bundleIdentifier isEqualToString:selectedID]) { self.selected = app; break; }
    if (!self.selected && !selectedID.length) self.selected = self.registered.firstObject;
    [self renderSelection];
}
- (void)setBackupTitle:(NSString *)title {
    self.backupName.text = title;
    self.backupCaption.hidden = !title.length;
    self.refreshCenter.constant = title.length ? -32 : -12;
}
- (void)refreshBackupForIDFV:(NSString *)idfv {
    if (![idfv isKindOfClass:NSString.class]) idfv = nil;
    NSString *bundle = self.selected.bundleIdentifier;
    BOOL sameIdentity = [bundle isEqual:self.captionBundle] && [idfv isEqual:self.captionIDFV];
    if (!sameIdentity) [self setBackupTitle:nil];
    self.captionBundle = bundle;
    self.captionIDFV = idfv;
    if (!bundle.length || !idfv.length || self.busy || [SHDWOperationCoordinator isRunning]) {
        self.captionQuery = nil;
        return;
    }
    if (sameIdentity && self.captionQuery) return;
    SHDWBackupService *query = [[SHDWBackupService alloc] initWithBundleIdentifier:bundle];
    self.captionQuery = query;
    __weak typeof(self) weakSelf = self;
    [query loadCurrentSnapshot:^(NSDictionary *snapshot, NSError *error) {
        typeof(self) self = weakSelf;
        if (!self || self.captionQuery != query) return;
        self.captionQuery = nil;
        NSString *title = snapshot[@"title"];
        // The current catalog entry keeps its title even when its data is live only.
        BOOL valid = !error && [snapshot[@"idfv"] isKindOfClass:NSString.class] &&
            [idfv caseInsensitiveCompare:snapshot[@"idfv"]] == NSOrderedSame &&
            ![snapshot[@"unavailable"] boolValue];
        [self setBackupTitle:valid && [title isKindOfClass:NSString.class] ? title : nil];
    }];
}
- (void)renderSelection {
    if (self.selected) [NSUserDefaults.standardUserDefaults setObject:self.selected.bundleIdentifier forKey:SHDWSelectedApplicationKey];
    [self.selector showApplications:self.registered selected:self.selected];
    NSDictionary *profile = [self renderCurrentState];
    [self refreshBackupForIDFV:profile[@"VendorIdentifier"]];
}
- (NSDictionary *)renderCurrentState {
    BOOL switchingIP = SHDWIPSwitchService.sharedService.running;
    self.ipSwitchButton.enabled = !switchingIP && !self.busy && ![SHDWOperationCoordinator isRunning];
    BOOL present = self.selected != nil; BOOL unavailable = self.busy || [SHDWOperationCoordinator isRunning]; self.selector.enabled = !unavailable; self.summary.enabled = !unavailable; self.manageButton.enabled = !unavailable; self.addButton.enabled = !unavailable; self.refreshControl.userInteractionEnabled = !unavailable; self.selector.hidden = !present && !self.registered.count; self.refreshControl.hidden = !present; self.summary.hidden = !present; self.addButton.hidden = present || self.registered.count > 0;
    SHDWFingerprintSnapshot *snapshot = present ? [[SHDWFingerprintStore sharedStore] snapshotForApplication:self.selected.bundleIdentifier] : nil;
    [self.selector showApplication:self.selected fingerprint:snapshot.displayIdentifier];
    BOOL locked = snapshot.locked;
    BOOL enabled = snapshot.enabled;
    [self.refreshControl setRefreshAllowed:enabled locked:!SHDWFingerprintLockAllows(locked, SHDWFingerprintLockOperationRefresh)];
    self.lockButton.hidden = !present; self.lockButton.enabled = present && !unavailable;
    [self.lockButton setImage:SHDWSymbol(locked ? @"lock.fill" : @"lock.open", 17) forState:UIControlStateNormal]; self.lockButton.tintColor = SHDWAccent();
    self.lockButton.accessibilityLabel = SHDWText(locked ? @"Unlock fingerprint" : @"Lock fingerprint");
    NSDictionary *configuration = snapshot.configuration ?: [SHDWFingerprintConfiguration defaultConfiguration];
    NSDictionary *systemProfile = [SHDWFingerprintConfiguration systemProfileForConfiguration:configuration];
    [self.summary showSystemVersion:systemProfile[@"Version"] ?: UIDevice.currentDevice.systemVersion region:[SHDWFingerprintConfiguration resolvedLocalizationForConfiguration:configuration][@"CountryCode"] ?: @"—" tlsEnabled:[SHDWFingerprintConfiguration usesCurlTransportForConfiguration:configuration]];
    NSDictionary *profile = snapshot.profile;
    if(![self.highlightedGPSIdentifier isEqual:self.selected.bundleIdentifier]) self.highlightedGPSIdentifier = nil;
    [self.summary showUpdatedAt:profile[@"UpdatedAt"] GPS:SHDWGPSConfigEnabled(configuration) ? profile[@"GPS"] : nil
        highlighted:self.highlightedGPSIdentifier != nil];
    [self.summary showGPSEnabled:present && SHDWGPSConfigEnabled(configuration)
        refreshAllowed:enabled && SHDWFingerprintLockAllows(locked, SHDWFingerprintLockOperationRefreshGPS) &&
            !unavailable && !switchingIP working:self.refreshingGPS];
    return profile;
}
- (void)chooseIPSwitch {
    if (self.busy) return;
    [self.selector setExpanded:NO animated:NO];
    [SHDWIPSwitchDialogViewController presentFromViewController:self];
}
- (void)manageApplications {
    if (self.busy || [SHDWOperationCoordinator isRunning]) return;
    [self.selector setExpanded:NO animated:NO];
    SHDWAppSelectionViewController *controller = [SHDWAppSelectionViewController new]; __weak typeof(self) weakSelf = self;
    controller.selectionChanged = ^(NSString *identifier, NSSet<NSString *> *removedIdentifiers) {
        typeof(self) self = weakSelf; if (!self) return;
        NSString *previous = self.selected.bundleIdentifier ?: [NSUserDefaults.standardUserDefaults stringForKey:SHDWSelectedApplicationKey];
        NSArray *registered = [[SHDWFingerprintStore sharedStore] registeredBundleIdentifiers]; self.selected = nil;
        if (identifier.length && [registered containsObject:identifier]) [NSUserDefaults.standardUserDefaults setObject:identifier forKey:SHDWSelectedApplicationKey];
        else if (previous.length && [removedIdentifiers containsObject:previous]) [NSUserDefaults.standardUserDefaults removeObjectForKey:SHDWSelectedApplicationKey];
        [self reloadApplications];
    };
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:controller]; [self presentViewController:navigation animated:YES completion:nil];
}
- (void)dismissApplicationSelector { [self.selector setExpanded:NO animated:YES]; }
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    return self.selector.expanded && ![touch.view isDescendantOfView:self.selector];
}
- (void)lockFingerprint {
    if (self.busy || [SHDWOperationCoordinator isRunning] || !self.selected) return;
    SHDWFingerprintStore *store = [SHDWFingerprintStore sharedStore];
    BOOL locked = [store lockedForApplication:self.selected.bundleIdentifier];
    NSError *error = nil;
    self.busy = YES;
    if (![SHDWOperationCoordinator beginOperation:&error]) {
        self.busy = NO;
        SHDWShowError(self, error);
        return;
    }
    if (![store setLocked:!locked forApplication:self.selected.bundleIdentifier error:&error]) SHDWShowError(self, error);
    [SHDWOperationCoordinator endOperation];
    self.busy = NO;
    [self renderCurrentState];
}
- (void)refreshFingerprint {
    if (self.busy || [SHDWOperationCoordinator isRunning] || !self.selected) return;
    SHDWFingerprintStore *store = [SHDWFingerprintStore sharedStore];
    if (![store enabledForApplication:self.selected.bundleIdentifier] ||
        !SHDWFingerprintLockAllows([store lockedForApplication:self.selected.bundleIdentifier], SHDWFingerprintLockOperationRefresh)) { [self renderSelection]; return; }
    NSError *activityError = nil; if (![SHDWOperationCoordinator beginOperation:&activityError]) { SHDWShowError(self, activityError); return; }
    [self.selector setExpanded:NO animated:YES];
    NSString *identifier = [self.selected.bundleIdentifier copy]; self.busy = YES; self.selector.enabled = NO; self.summary.enabled = NO; self.manageButton.enabled = NO; self.lockButton.enabled = NO; [self.refreshControl setWorking:YES];
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.operationQueue, ^{ NSError *error = nil;
        SHDWFingerprintStore *store = SHDWFingerprintStore.sharedStore;
        NSDictionary *before = [store profileForBundleIdentifier:identifier];
        BOOL success = [store refreshApplication:identifier error:&error];
        BOOL changed = ![before isEqual:[store profileForBundleIdentifier:identifier]];
        dispatch_async(dispatch_get_main_queue(), ^{ [SHDWOperationCoordinator endOperation]; typeof(self) self = weakSelf; if (!self) return; self.busy = NO; self.selector.enabled = YES; self.summary.enabled = YES; self.manageButton.enabled = YES; [self.refreshControl setWorking:NO]; [self reloadApplications];
            if (success && changed && [self.selected.bundleIdentifier isEqualToString:identifier]) [self.refreshControl showCompleted]; else if (!success) SHDWShowError(self, error);
        });
    });
}
- (void)refreshGPS {
    if(self.busy || [SHDWOperationCoordinator isRunning] || SHDWIPSwitchService.sharedService.running || !self.selected) return;
    SHDWFingerprintStore *store = SHDWFingerprintStore.sharedStore;
    NSString *identifier = [self.selected.bundleIdentifier copy];
    if(![store enabledForApplication:identifier] ||
        !SHDWFingerprintLockAllows([store lockedForApplication:identifier], SHDWFingerprintLockOperationRefreshGPS) ||
        !SHDWGPSConfigEnabled([store configurationForApplication:identifier])) { [self renderSelection]; return; }
    NSError *activityError = nil;
    self.busy = YES;
    if(![SHDWOperationCoordinator beginOperation:&activityError]) { self.busy = NO; SHDWShowError(self, activityError); return; }
    [self.selector setExpanded:NO animated:YES];
    self.refreshingGPS = YES; [self renderCurrentState];
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.operationQueue, ^{
        NSError *error = nil;
        SHDWFingerprintStore *store = SHDWFingerprintStore.sharedStore;
        NSDictionary *beforeGPS = [store profileForBundleIdentifier:identifier][@"GPS"];
        BOOL success = [store refreshGPSForApplication:identifier error:&error];
        NSDictionary *afterGPS = [store profileForBundleIdentifier:identifier][@"GPS"];
        BOOL changed = success && SHDWGPSCoordinatesValid(afterGPS[@"Latitude"], afterGPS[@"Longitude"]) &&
            (![beforeGPS[@"Latitude"] isEqual:afterGPS[@"Latitude"]] || ![beforeGPS[@"Longitude"] isEqual:afterGPS[@"Longitude"]]);
        dispatch_async(dispatch_get_main_queue(), ^{
            [SHDWOperationCoordinator endOperation];
            typeof(self) self = weakSelf; if(!self) return;
            if(success) { self.highlightedGPSIdentifier = changed ? identifier : nil; self.gpsHighlightGeneration++; }
            self.busy = NO; self.refreshingGPS = NO; [self renderCurrentState];
            if(success && changed) {
                NSUInteger generation = self.gpsHighlightGeneration;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                    typeof(self) self = weakSelf;
                    if(!self || self.gpsHighlightGeneration != generation || ![self.highlightedGPSIdentifier isEqual:identifier]) return;
                    self.highlightedGPSIdentifier = nil;
                    [self renderCurrentState];
                });
            }
            if(![self.selected.bundleIdentifier isEqual:identifier] || !self.view.window ||
                self.tabBarController.selectedViewController != self.navigationController) return;
            if(!success) {
                NSString *message = SHDWText(error.localizedDescription ?: @"Could not prepare the GPS fingerprint.");
                NSError *localized = [NSError errorWithDomain:error.domain ?: @"Shadow" code:error.code
                    userInfo:@{NSLocalizedDescriptionKey:message}];
                SHDWShowError(self, localized);
            }
        });
    });
}
- (void)activityChanged {
    if (self.isViewLoaded && !self.busy) [self reloadApplications];
}
- (void)presentCleanupForApplication:(SHDWInstalledApplication *)application {
    if ([SHDWOperationCoordinator isRunning] || !self.view.window || self.tabBarController.selectedViewController != self.navigationController) return;
    SHDWCleanupViewController *controller = [[SHDWCleanupViewController alloc] initWithApplication:application];
    __weak typeof(self) weakSelf = self; controller.completion = ^{ [weakSelf reloadApplications]; };
    [self presentViewController:controller animated:YES completion:nil];
}
- (void)showCleanup {
    if (self.busy || [SHDWOperationCoordinator isRunning] || !self.selected) return;
    [self.selector setExpanded:NO animated:NO];
    SHDWInstalledApplication *application = self.selected;
    self.cleanupBackupService = [[SHDWBackupService alloc] initWithBundleIdentifier:application.bundleIdentifier];
    SHDWBackupPromptViewController *prompt = [[SHDWBackupPromptViewController alloc] initWithApplication:application service:self.cleanupBackupService];
    __weak typeof(self) weakSelf = self;
    prompt.proceed = ^(BOOL cleanupCompleted) {
        if (cleanupCompleted) {
            [weakSelf reloadApplications];
        } else {
            [weakSelf presentCleanupForApplication:application];
        }
    };
    if (self.view.window && self.tabBarController.selectedViewController == self.navigationController) [self presentViewController:prompt animated:YES completion:nil];
}
- (void)showDetails { if (self.busy || [SHDWOperationCoordinator isRunning] || !self.selected) return; [self.selector setExpanded:NO animated:NO]; [self.navigationController pushViewController:[[SHDWFingerprintDetailViewController alloc] initWithBundleIdentifier:self.selected.bundleIdentifier name:self.selected.name] animated:YES]; }
@end
