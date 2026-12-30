#import "FingerprintDetailViewController.h"
#import "Appearance/Theme.h"
#import "Services/OperationCoordinator.h"
#import <Shadow/Fingerprint.h>
#import <Shadow/FingerprintConfiguration.h>
#import <Shadow/FingerprintGPS.h>

// A selection stays local until Done; the store enforces the lock again on save.
@interface SHDWConfigurationSelectionController : UITableViewController <UISearchResultsUpdating>
@property(nonatomic, copy) NSArray<NSDictionary *> *options;
@property(nonatomic, strong) NSMutableSet<NSString *> *selection;
@property(nonatomic) BOOL multiple;
@property(nonatomic) BOOL searchable;
@property(nonatomic, copy) NSArray<NSDictionary *> *filteredOptions;
@property(nonatomic, strong) UISearchController *searchController;
@property(nonatomic, copy) BOOL (^saveSelection)(NSSet<NSString *> *selection);
@end
@implementation SHDWConfigurationSelectionController
- (void)viewDidLoad {
    [super viewDidLoad]; SHDWConfigureSettingsTable(self.tableView); self.view.backgroundColor = SHDWBackground(); self.tableView.rowHeight = 46;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:SHDWText(@"Done") style:UIBarButtonItemStyleDone target:self action:@selector(done)];
    self.filteredOptions = self.options;
    if (self.searchable) {
        self.searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
        self.searchController.searchResultsUpdater = self; self.searchController.obscuresBackgroundDuringPresentation = NO;
        self.searchController.searchBar.placeholder = SHDWText(@"Search");
        self.navigationItem.searchController = self.searchController; self.navigationItem.hidesSearchBarWhenScrolling = NO;
        self.definesPresentationContext = YES;
    }
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return self.filteredOptions.count; }
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *option = self.filteredOptions[indexPath.row];
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    cell.textLabel.text = option[@"Name"]; cell.textLabel.textColor = SHDWInk(); cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline]; cell.detailTextLabel.text = option[@"Detail"]; cell.tintColor = SHDWAccent();
    cell.accessoryType = [self.selection containsObject:option[@"ID"]] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    NSString *identifier = self.filteredOptions[indexPath.row][@"ID"];
    if (!self.multiple) [self.selection removeAllObjects];
    if (self.multiple && [self.selection containsObject:identifier]) [self.selection removeObject:identifier]; else [self.selection addObject:identifier];
    [tableView reloadData];
}
- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    NSString *query = [searchController.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    self.filteredOptions = query.length ? [self.options filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *option, NSDictionary *bindings) {
        for (NSString *key in @[@"Name", @"Detail", @"ID"]) if ([option[key] rangeOfString:query options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location != NSNotFound && [option[key] length]) return YES;
        return NO;
    }]] : self.options;
    [self.tableView reloadData];
}
- (void)done { if (self.saveSelection(self.selection)) [self.navigationController popViewControllerAnimated:YES]; }
@end

@interface SHDWFingerprintDetailViewController ()
@property(nonatomic, copy) NSString *bundleIdentifier;
@property(nonatomic) BOOL savingGPS;
@property(nonatomic, strong) SHDWFingerprintSnapshot *snapshot;
@property(nonatomic, copy) NSDictionary *localization;
@end
@implementation SHDWFingerprintDetailViewController
- (instancetype)initWithBundleIdentifier:(NSString *)bundleIdentifier name:(NSString *)name {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) { _bundleIdentifier = [bundleIdentifier copy]; self.title = name; } return self;
}
- (void)viewDidLoad {
    [super viewDidLoad]; SHDWConfigureSettingsTable(self.tableView); self.view.backgroundColor = SHDWBackground(); self.tableView.rowHeight = 46; self.tableView.estimatedRowHeight = 46; self.tableView.accessibilityIdentifier = @"fingerprint.details";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithImage:nil style:UIBarButtonItemStylePlain target:self action:@selector(lockFingerprint)];
    self.navigationItem.rightBarButtonItem.accessibilityIdentifier = @"fingerprint.locked";
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(reloadDetails)
        name:UIApplicationWillEnterForegroundNotification object:nil];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadDetails];
}
- (void)readSnapshot {
    self.snapshot = [[SHDWFingerprintStore sharedStore] snapshotForApplication:self.bundleIdentifier];
    self.localization = [SHDWFingerprintConfiguration resolvedLocalizationForConfiguration:self.snapshot.configuration];
    [self updateLockButton];
}
- (void)reloadDetails {
    [self readSnapshot];
    [self.tableView reloadData];
}
- (NSString *)nativeSystemDetail {
    NSDictionary *system = [SHDWFingerprintConfiguration resolvedSystemForConfiguration:@{@"System": @{@"Mode": @"native"}}];
    NSString *version = UIDevice.currentDevice.systemVersion;
    NSString *build = system[@"Build"];
    return build.length ? [NSString stringWithFormat:@"%@ (%@)", version, build] : version;
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return section == 0 ? 10 : 2; }
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil]; cell.selectionStyle = UITableViewCellSelectionStyleNone; cell.textLabel.textColor = SHDWInk(); cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline]; cell.detailTextLabel.font = cell.textLabel.font; cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    if (indexPath.section == 0) {
        NSDictionary *configuration = self.snapshot.configuration;
        SHDWFingerprintLockOperation operation = indexPath.row == 9 ? SHDWFingerprintLockOperationGPSEnabled : SHDWFingerprintLockOperationConfiguration;
        BOOL locked = !SHDWFingerprintLockAllows(self.snapshot.locked, operation);
        cell.textLabel.textColor = locked ? UIColor.secondaryLabelColor : SHDWInk();
        NSDictionary *localization = self.localization;
        NSArray *labels = @[@"iOS", SHDWText(@"Region"), SHDWText(@"Time zone"), SHDWText(@"Language"), SHDWText(@"Network"), SHDWText(@"Receipt interception"), SHDWText(@"Advertising tracking"), SHDWText(@"Network privacy"), SHDWText(@"TLS fingerprint"), SHDWText(@"GPS fingerprint")];
        cell.textLabel.text = labels[indexPath.row];
        cell.accessibilityIdentifier = @[@"fingerprint.system", @"fingerprint.region", @"fingerprint.time-zone", @"fingerprint.language", @"fingerprint.network", @"fingerprint.receipts-row", @"fingerprint.advertising-mode", @"fingerprint.network-privacy-row", @"fingerprint.tls-row", @"fingerprint.gps-row"][indexPath.row];
        if (indexPath.row == 0) {
            NSDictionary *profile = [SHDWFingerprintConfiguration systemProfileForConfiguration:configuration];
            cell.detailTextLabel.text = profile[@"Version"] ?: [self nativeSystemDetail];
        } else if (indexPath.row == 1) cell.detailTextLabel.text = localization[@"CountryCode"] ?: @"—";
        else if (indexPath.row == 2) cell.detailTextLabel.text = localization[@"TimeZone"];
        else if (indexPath.row == 3) cell.detailTextLabel.text = [localization[@"Languages"] firstObject] ?: @"—";
        else if (indexPath.row == 4) {
            NSArray *technologies = configuration[@"Network"][@"RadioTechnologies"];
            NSMutableArray *values = [NSMutableArray new];
            for (NSString *value in [SHDWFingerprintConfiguration supportedRadioTechnologies]) if ([technologies containsObject:value]) [values addObject:value.uppercaseString];
            cell.detailTextLabel.text = values.count ? [values componentsJoinedByString:@" / "] : @"—";
        } else if (indexPath.row == 6) {
            NSString *mode=configuration[@"Advertising"][@"Mode"] ?: @"zero";
            cell.detailTextLabel.text=SHDWText([mode isEqual:@"zero"] ? @"Disable tracking" : [mode isEqual:@"system"] ? @"Follow system" : @"Advertising fingerprint");
        } else if (indexPath.row == 7) {
            UISwitch *toggle = [UISwitch new]; toggle.onTintColor = SHDWAccent();
            toggle.on = [SHDWFingerprintConfiguration usesNetworkPrivacyForConfiguration:configuration];
            toggle.enabled = !locked;
            toggle.accessibilityIdentifier = @"fingerprint.network-privacy";
            [toggle addTarget:self action:@selector(networkPrivacyChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
        } else if (indexPath.row == 8) {
            UISwitch *toggle = [UISwitch new]; toggle.onTintColor = SHDWAccent();
            toggle.on = [SHDWFingerprintConfiguration usesCurlTransportForConfiguration:configuration]; toggle.enabled = !locked;
            toggle.accessibilityIdentifier = @"fingerprint.tls";
            [toggle addTarget:self action:@selector(tlsChanged:) forControlEvents:UIControlEventValueChanged]; cell.accessoryView = toggle;
        } else if (indexPath.row == 9) {
            UISwitch *toggle = [UISwitch new];
            toggle.onTintColor = SHDWAccent();
            toggle.on = SHDWGPSConfigEnabled(configuration);
            toggle.enabled = !locked && !self.savingGPS;
            toggle.accessibilityIdentifier = @"fingerprint.gps";
            [toggle addTarget:self action:@selector(gpsChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
            if (toggle.on) {
                NSDictionary *location = self.snapshot.profile[@"GPS"];
                cell.detailTextLabel.text = SHDWGPSCoordinatesValid(location[@"Latitude"], location[@"Longitude"])
                    ? [NSString stringWithFormat:@"%.4f, %.4f", [location[@"Latitude"] doubleValue], [location[@"Longitude"] doubleValue]]
                    : SHDWText(@"Refresh fingerprint");
            }
        } else {
            UISwitch *toggle = [UISwitch new]; toggle.onTintColor = SHDWAccent(); toggle.on = [configuration[@"Receipts"][@"InterceptEnabled"] boolValue]; toggle.enabled = !locked;
            toggle.accessibilityIdentifier = @"fingerprint.receipts"; [toggle addTarget:self action:@selector(receiptsChanged:) forControlEvents:UIControlEventValueChanged]; cell.accessoryView = toggle;
        }
        if ((indexPath.row <= 4 && indexPath.row != 2) || indexPath.row == 6) {
            cell.accessoryType = locked ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
            cell.selectionStyle = locked ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
        }
    } else if (indexPath.row == 0) {
        cell.textLabel.text = SHDWText(@"Enable fingerprint");
        UISwitch *toggle = [UISwitch new]; toggle.onTintColor = SHDWAccent();
        toggle.on = self.snapshot.enabled;
        toggle.enabled = !self.snapshot.locked;
        cell.textLabel.textColor = toggle.enabled ? SHDWInk() : UIColor.secondaryLabelColor;
        [toggle addTarget:self action:@selector(enabledChanged:) forControlEvents:UIControlEventValueChanged];
        toggle.accessibilityIdentifier = @"fingerprint.enabled"; cell.accessoryView = toggle;
    } else {
        BOOL enabled = [[SHDWFingerprintStore sharedStore] shadowEnabledForApplication:self.bundleIdentifier];
        cell.textLabel.text = SHDWText(@"Shadow status");
        UISwitch *status = [UISwitch new]; status.onTintColor = SHDWAccent(); status.on = enabled; status.enabled = !self.snapshot.locked; [status addTarget:self action:@selector(shadowChanged:) forControlEvents:UIControlEventValueChanged]; status.accessibilityIdentifier = @"fingerprint.shadow-status"; cell.accessoryView = status;
        cell.textLabel.textColor = status.enabled ? SHDWInk() : UIColor.secondaryLabelColor;
    } return cell;
}
- (void)enabledChanged:(UISwitch *)toggle {
    NSError *error = nil;
    if (![[SHDWFingerprintStore sharedStore] setEnabled:toggle.on forApplication:self.bundleIdentifier error:&error]) {
        [self reloadDetails];
        SHDWShowError(self, error);
        return;
    }
    [self readSnapshot];
    toggle.on = self.snapshot.enabled;
}
- (void)updateLockButton {
    BOOL locked = self.snapshot.locked;
    self.navigationItem.rightBarButtonItem.image = SHDWSymbol(locked ? @"lock.fill" : @"lock.open", 17);
    self.navigationItem.rightBarButtonItem.accessibilityLabel = SHDWText(locked ? @"Unlock fingerprint" : @"Lock fingerprint");
    self.navigationItem.rightBarButtonItem.enabled = !self.savingGPS && ![SHDWOperationCoordinator isRunning];
}
- (void)lockFingerprint {
    if (self.savingGPS || [SHDWOperationCoordinator isRunning]) return;
    NSError *error = nil;
    if (![SHDWOperationCoordinator beginOperation:&error]) { SHDWShowError(self, error); return; }
    SHDWFingerprintStore *store = [SHDWFingerprintStore sharedStore];
    if (![store setLocked:![store lockedForApplication:self.bundleIdentifier] forApplication:self.bundleIdentifier error:&error]) SHDWShowError(self, error);
    [SHDWOperationCoordinator endOperation];
    [self reloadDetails];
}
- (void)shadowChanged:(UISwitch *)toggle {
    NSError *error = nil;
    SHDWFingerprintStore *store = [SHDWFingerprintStore sharedStore];
    if (![store setShadowEnabled:toggle.on forApplication:self.bundleIdentifier error:&error]) {
        toggle.on = [store shadowEnabledForApplication:self.bundleIdentifier];
        SHDWShowError(self, error);
    }
}
- (BOOL)saveConfiguration:(NSDictionary *)configuration {
    NSError *error = nil;
    BOOL saved = [[SHDWFingerprintStore sharedStore] setConfiguration:configuration forApplication:self.bundleIdentifier error:&error];
    if (!saved) SHDWShowError(self.navigationController.topViewController ?: self, error);
    return saved;
}
- (NSDictionary *)saveSwitchConfiguration:(NSDictionary *)configuration {
    BOOL wasLocked = self.snapshot.locked;
    BOOL saved = [self saveConfiguration:configuration];
    [self readSnapshot];
    if (!saved || wasLocked != self.snapshot.locked) [self.tableView reloadData];
    return self.snapshot.configuration;
}
- (void)tlsChanged:(UISwitch *)toggle {
    NSMutableDictionary *configuration = [[[SHDWFingerprintStore sharedStore] configurationForApplication:self.bundleIdentifier] mutableCopy];
    NSMutableDictionary *network = [configuration[@"Network"] mutableCopy] ?: [NSMutableDictionary new];
    network[@"Transport"] = toggle.on ? @"auto" : @"native";
    configuration[@"Network"] = network;
    NSDictionary *saved = [self saveSwitchConfiguration:configuration];
    toggle.on = [SHDWFingerprintConfiguration usesCurlTransportForConfiguration:saved];
}
- (void)networkPrivacyChanged:(UISwitch *)toggle {
    NSMutableDictionary *configuration = [[[SHDWFingerprintStore sharedStore] configurationForApplication:self.bundleIdentifier] mutableCopy];
    NSMutableDictionary *network = [configuration[@"Network"] mutableCopy] ?: [NSMutableDictionary new];
    network[@"Privacy"] = @(toggle.on);
    configuration[@"Network"] = network;
    NSDictionary *saved = [self saveSwitchConfiguration:configuration];
    toggle.on = [SHDWFingerprintConfiguration usesNetworkPrivacyForConfiguration:saved];
}
- (void)gpsChanged:(UISwitch *)toggle {
    NSError *operationError = nil;
    if (![SHDWOperationCoordinator beginOperation:&operationError]) {
        [self reloadDetails];
        SHDWShowError(self, operationError);
        return;
    }
    BOOL enabled = toggle.on;
    NSString *identifier = self.bundleIdentifier;
    self.savingGPS = YES;
    self.tableView.userInteractionEnabled = NO;
    [self updateLockButton];
    toggle.enabled = NO;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        BOOL saved = [[SHDWFingerprintStore sharedStore] setGPSEnabled:enabled forApplication:identifier error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            [SHDWOperationCoordinator endOperation];
            self.savingGPS = NO;
            self.tableView.userInteractionEnabled = YES;
            [self reloadDetails];
            if (!saved && self.viewIfLoaded.window) {
                NSString *message = SHDWText(error.localizedDescription ?: @"Could not prepare the GPS fingerprint.");
                NSError *localized = [NSError errorWithDomain:error.domain ?: @"Shadow" code:error.code
                    userInfo:@{NSLocalizedDescriptionKey: message}];
                SHDWShowError(self, localized);
            }
        });
    });
}
- (void)receiptsChanged:(UISwitch *)toggle {
    NSMutableDictionary *configuration = [[[SHDWFingerprintStore sharedStore] configurationForApplication:self.bundleIdentifier] mutableCopy];
    configuration[@"Receipts"] = @{@"InterceptEnabled": @(toggle.on)};
    NSDictionary *saved = [self saveSwitchConfiguration:configuration];
    toggle.on = [saved[@"Receipts"][@"InterceptEnabled"] boolValue];
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != 0 || indexPath.row == 2 || indexPath.row == 5 || indexPath.row > 6) return;
    SHDWFingerprintStore *store = [SHDWFingerprintStore sharedStore];
    if (!SHDWFingerprintLockAllows([store lockedForApplication:self.bundleIdentifier], SHDWFingerprintLockOperationConfiguration)) return;
    NSDictionary *configuration = [store configurationForApplication:self.bundleIdentifier];
    SHDWConfigurationSelectionController *controller = [[SHDWConfigurationSelectionController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    controller.multiple = indexPath.row == 4;
    controller.title = SHDWText(@[@"System version", @"Region", @"Time zone", @"Language", @"Network", @"Receipt interception", @"Advertising tracking"][indexPath.row]);
    NSString *localizationKey = indexPath.row == 1 ? @"Region" : indexPath.row == 3 ? @"Language" : nil;
    if (indexPath.row == 6) {
        controller.title=SHDWText(@"Advertising tracking");
        NSMutableArray *options = [NSMutableArray new];
        NSDictionary *names = @{@"perApp":@"Advertising fingerprint", @"zero":@"Disable tracking", @"system":@"Follow system"};
        for (NSString *mode in [SHDWFingerprintConfiguration supportedAdvertisingModes])
            [options addObject:@{@"ID":mode, @"Name":SHDWText(names[mode] ?: mode)}];
        controller.options = options;
        controller.selection=[NSMutableSet setWithObject:configuration[@"Advertising"][@"Mode"] ?: @"zero"];
    } else if (controller.multiple) {
        NSMutableArray *options = [NSMutableArray new];
        for (NSString *radio in [SHDWFingerprintConfiguration supportedRadioTechnologies])
            [options addObject:@{@"ID":radio, @"Name":radio.uppercaseString}];
        controller.options = options;
        controller.selection = [NSMutableSet setWithArray:configuration[@"Network"][@"RadioTechnologies"] ?: @[]];
    } else if (localizationKey) {
        controller.searchable = NO;
        NSMutableDictionary *nativeConfiguration = [configuration mutableCopy];
        nativeConfiguration[@"Localization"] = [SHDWFingerprintConfiguration localizationForRegion:@"native"];
        NSDictionary *native = [SHDWFingerprintConfiguration resolvedLocalizationForConfiguration:nativeConfiguration];
        NSString *nativeValue = [localizationKey isEqual:@"Region"] ? native[@"CountryCode"] : [localizationKey isEqual:@"Language"] ? [native[@"Languages"] firstObject] : native[@"TimeZone"];
        NSMutableArray *options = [NSMutableArray arrayWithObject:@{@"ID": @"native", @"Name": SHDWText(@"Use device system"), @"Detail": nativeValue ?: @"—"}];
        NSLocale *displayLocale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US"];
        for (NSString *region in [SHDWFingerprintConfiguration supportedLocalizationRegions]) {
            NSDictionary *preset = [SHDWFingerprintConfiguration localizationForRegion:region];
            NSString *identifier = preset[localizationKey];
            NSString *detail = [localizationKey isEqual:@"Region"] ?
                [displayLocale displayNameForKey:NSLocaleCountryCode value:identifier] :
                [displayLocale displayNameForKey:NSLocaleIdentifier value:identifier];
            [options addObject:@{@"ID":identifier, @"Name":identifier, @"Detail":detail ?: identifier}];
        }
        controller.options = options;
        controller.selection = [NSMutableSet setWithObject:configuration[@"Localization"][localizationKey] ?: @"native"];
    } else {
        NSMutableArray *options = [NSMutableArray arrayWithObject:@{@"ID": @"native", @"Name": SHDWText(@"Use device system"), @"Detail": [self nativeSystemDetail]}];
        for (NSDictionary *profile in [SHDWFingerprintConfiguration systemProfilesForCurrentDevice]) [options addObject:@{@"ID": profile[@"ID"], @"Name": profile[@"Version"], @"Detail": profile[@"Build"] ?: @""}];
        controller.options = options;
        controller.selection = [NSMutableSet setWithObject:[configuration[@"System"][@"Mode"] isEqual:@"profile"] ? configuration[@"System"][@"ProfileID"] : @"native"];
    }
    __weak typeof(self) weakSelf = self; BOOL network = controller.multiple; BOOL advertising=indexPath.row==6;
    controller.saveSelection = ^BOOL(NSSet<NSString *> *selection) {
        typeof(self) self = weakSelf; if (!self) return NO;
        NSDictionary *current = [[SHDWFingerprintStore sharedStore] configurationForApplication:self.bundleIdentifier];
        NSMutableDictionary *latest = [current mutableCopy];
        if (advertising) {
            latest[@"Advertising"]=@{@"Mode":selection.anyObject ?: @"zero"};
        } else if (network) {
            NSMutableArray *technologies = [NSMutableArray new];
            for (NSString *value in [SHDWFingerprintConfiguration supportedRadioTechnologies]) if ([selection containsObject:value]) [technologies addObject:value];
            NSMutableDictionary *networkConfiguration = [latest[@"Network"] mutableCopy] ?: [NSMutableDictionary new];
            networkConfiguration[@"RadioTechnologies"] = technologies;
            latest[@"Network"] = networkConfiguration;
        } else if (localizationKey) {
            NSString *identifier = selection.anyObject ?: @"native";
            NSDictionary *localization = [localizationKey isEqual:@"Region"] ?
                [SHDWFingerprintConfiguration localizationForRegion:identifier] :
                [SHDWFingerprintConfiguration localizationForLanguage:identifier];
            if (!localization) return NO;
            latest[@"Localization"] = localization;
        } else {
            NSString *identifier = selection.anyObject ?: @"native";
            latest[@"System"] = [identifier isEqual:@"native"] ? @{@"Mode": @"native"} : @{@"Mode": @"profile", @"ProfileID": identifier};
        }
        return [latest isEqual:current] || [self saveConfiguration:latest];
    };
    [self.navigationController pushViewController:controller animated:YES];
}
@end
