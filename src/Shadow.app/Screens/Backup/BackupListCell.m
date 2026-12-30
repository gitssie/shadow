#import "BackupListCell.h"
#import "Appearance/Theme.h"
#import "Services/BackupPolicy.h"
#import "Services/BackupPresentation.h"
#import "../../../AppState/BackupStatus.h"

static NSNotificationName const BackupDatesChanged = @"Shadow.BackupDatesChanged";

NSString *SHDWBackupDate(id value) {
    if (![value isKindOfClass:NSDate.class]) return @"—";
    NSCAssert(NSThread.isMainThread, @"Backup dates are presented on the main thread");
    static NSDateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        for (NSString *name in @[NSCurrentLocaleDidChangeNotification, NSSystemTimeZoneDidChangeNotification,
                                 UIApplicationSignificantTimeChangeNotification]) {
            [center addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
                formatter = nil;
                [NSNotificationCenter.defaultCenter postNotificationName:BackupDatesChanged object:nil];
            }];
        }
    });
    if (!formatter) {
        formatter = [NSDateFormatter new];
        formatter.dateFormat = @"MM-dd HH:mm";
    }
    return [formatter stringFromDate:value];
}

static NSString *Abbreviate(NSString *value) {
    if (value.length <= 16) return value ?: @"—";
    return [NSString stringWithFormat:@"%@…%@", [value substringToIndex:8], [value substringFromIndex:value.length - 6]];
}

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

static UIStackView *Row(NSArray<UIView *> *views, CGFloat spacing) {
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:views];
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = spacing;
    return stack;
}

static CGFloat TextWidth(NSString *text, UIFont *font) {
    return ceil([text sizeWithAttributes:@{NSFontAttributeName:font}].width) + 2;
}

@implementation SHDWBackupListCell {
    UIImageView *_owner, *_current, *_storage;
    UILabel *_title, *_region, *_digest, *_detail, *_ordered;
    NSLayoutConstraint *_businessWidth, *_orderedWidth, *_orderedSpacing;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)identifier {
    if (!(self = [super initWithStyle:style reuseIdentifier:identifier])) return nil;
    self.selectionStyle = UITableViewCellSelectionStyleNone;
    self.backgroundColor = UIColor.whiteColor;

    _owner = [UIImageView new];
    _owner.contentMode = UIViewContentModeScaleAspectFit;
    _owner.isAccessibilityElement = YES;
    _region = [UILabel new];
    _region.font = [UIFont systemFontOfSize:12];
    _region.textColor = UIColor.secondaryLabelColor;
    [_region setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *location = Row(@[_owner, _region], 6);

    _current = [[UIImageView alloc] initWithImage:SHDWSymbol(@"checkmark.circle.fill", 12)];
    _current.tintColor = SHDWAccent();
    _current.contentMode = UIViewContentModeScaleAspectFit;
    _current.isAccessibilityElement = YES;
    _current.accessibilityLabel = SHDWText(@"Current");
    _title = [UILabel new];
    _title.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    _title.textColor = SHDWInk();
    [_title setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *name = Row(@[_current, _title], 5);

    UIImageView *fingerprint = [[UIImageView alloc] initWithImage:SHDWSymbol(@"touchid", 12)];
    fingerprint.tintColor = [SHDWAccent() colorWithAlphaComponent:0.65];
    fingerprint.contentMode = UIViewContentModeScaleAspectFit;
    _digest = [UILabel new];
    _digest.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightRegular];
    _digest.textColor = UIColor.secondaryLabelColor;
    [_digest setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    _detail = [UILabel new];
    _detail.font = [UIFont systemFontOfSize:10];
    _detail.textAlignment = NSTextAlignmentRight;
    _storage = [[UIImageView alloc] initWithImage:SHDWSymbol(@"externaldrive", 10)];
    _storage.tintColor = SHDWAccent();
    _storage.contentMode = UIViewContentModeScaleAspectFit;
    UIStackView *details = Row(@[_storage, _detail], 4);

    _businessButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _businessButton.backgroundColor = UIColor.clearColor;
    _businessButton.titleLabel.font = [UIFont systemFontOfSize:10 weight:UIFontWeightRegular];
    _businessButton.titleLabel.lineBreakMode = NSLineBreakByClipping;
    _businessButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
    [_businessButton setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    _ordered = [UILabel new];
    _ordered.font = [UIFont monospacedDigitSystemFontOfSize:9 weight:UIFontWeightRegular];
    _ordered.textColor = SHDWAccent();
    _ordered.textAlignment = NSTextAlignmentRight;
    _actionsButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_actionsButton setImage:SHDWSymbol(@"ellipsis", 17) forState:UIControlStateNormal];
    _actionsButton.tintColor = SHDWInk();

    UIView *content = self.contentView;
    for (UIView *view in @[location, name, fingerprint, _digest, details, _ordered, _businessButton, _actionsButton]) {
        view.translatesAutoresizingMaskIntoConstraints = NO;
        [content addSubview:view];
    }
    _businessWidth = [_businessButton.widthAnchor constraintEqualToConstant:22];
    _orderedWidth = [_ordered.widthAnchor constraintEqualToConstant:0];
    _orderedSpacing = [_ordered.trailingAnchor constraintEqualToAnchor:_businessButton.leadingAnchor];
    NSLayoutConstraint *markerWidth = [_current.widthAnchor constraintEqualToConstant:12];
    markerWidth.priority = UILayoutPriorityRequired - 1; // A hidden arranged view collapses to zero width.
    [NSLayoutConstraint activateConstraints:@[
        [name.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16],
        [name.topAnchor constraintEqualToAnchor:content.topAnchor constant:10],
        [name.trailingAnchor constraintEqualToAnchor:_ordered.leadingAnchor constant:-6],
        markerWidth, [_current.heightAnchor constraintEqualToConstant:14],
        [_businessButton.centerYAnchor constraintEqualToAnchor:name.centerYAnchor],
        _businessWidth, [_businessButton.heightAnchor constraintEqualToConstant:16],
        [_businessButton.trailingAnchor constraintEqualToAnchor:_actionsButton.leadingAnchor constant:4],
        _orderedWidth, _orderedSpacing, [_ordered.centerYAnchor constraintEqualToAnchor:name.centerYAnchor],
        [_owner.widthAnchor constraintEqualToConstant:12], [_owner.heightAnchor constraintEqualToConstant:14],
        [location.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16],
        [location.centerYAnchor constraintEqualToAnchor:_digest.centerYAnchor],
        [fingerprint.leadingAnchor constraintEqualToAnchor:location.trailingAnchor constant:6],
        [fingerprint.centerYAnchor constraintEqualToAnchor:_digest.centerYAnchor],
        [fingerprint.widthAnchor constraintEqualToConstant:12], [fingerprint.heightAnchor constraintEqualToConstant:12],
        [_digest.leadingAnchor constraintEqualToAnchor:fingerprint.trailingAnchor constant:6],
        [_digest.topAnchor constraintEqualToAnchor:name.bottomAnchor constant:5],
        [details.leadingAnchor constraintGreaterThanOrEqualToAnchor:_digest.trailingAnchor constant:8],
        [details.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16],
        [details.centerYAnchor constraintEqualToAnchor:_digest.centerYAnchor],
        [_actionsButton.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-6],
        [_actionsButton.centerYAnchor constraintEqualToAnchor:name.centerYAnchor],
        [_actionsButton.widthAnchor constraintEqualToConstant:44], [_actionsButton.heightAnchor constraintEqualToConstant:32]
    ]];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(datesChanged:) name:BackupDatesChanged object:nil];
    return self;
}

- (void)prepareForReuse {
    [super prepareForReuse];
    _snapshot = nil;
}

- (void)datesChanged:(NSNotification *)note {
    (void)note;
    if (_snapshot) [self updateDates];
}

- (void)updateDates {
    BOOL liveOnly = [_snapshot[@"activeWithoutBackup"] boolValue];
    BOOL unavailable = [_snapshot[@"unavailable"] boolValue];
    _storage.hidden = !liveOnly || unavailable;
    _detail.textColor = unavailable ? UIColor.systemRedColor : UIColor.secondaryLabelColor;
    _detail.numberOfLines = 1;
    if (unavailable) {
        _detail.text = SHDWText(@"Backup unavailable");
    } else if (liveOnly) {
        _detail.text = [_snapshot[@"date"] isKindOfClass:NSDate.class] ? SHDWBackupDate(_snapshot[@"date"]) : nil;
    } else {
        NSString *size = [NSByteCountFormatter stringFromByteCount:[_snapshot[@"size"] longLongValue]
                                                      countStyle:NSByteCountFormatterCountStyleFile];
        _detail.text = [NSString stringWithFormat:@"%@ · %@", SHDWBackupDate(_snapshot[@"date"]), size];
        NSString *status = _snapshot[@"status"];
        if (![@[SHDWBackupStatusBackedUp, SHDWBackupStatusRestored, SHDWBackupStatusResetting] containsObject:status ?: @""]) {
            NSString *workflow = SHDWBackupStatusTitle(status);
            if (workflow.length) {
                _detail.numberOfLines = 2;
                _detail.text = [NSString stringWithFormat:@"%@\n%@", workflow, _detail.text];
            }
        }
    }
    BOOL ordered = [_snapshot[@"orderedAt"] isKindOfClass:NSDate.class];
    _ordered.text = ordered ? SHDWBackupDate(_snapshot[@"orderedAt"]) : @"";
    _orderedWidth.constant = ordered ? TextWidth(_ordered.text, _ordered.font) : 0;
    _orderedSpacing.constant = ordered ? -4 : 0;
    _ordered.accessibilityLabel = [NSString stringWithFormat:@"%@: %@", SHDWText(@"Order date"), _ordered.text];
}

- (void)configureWithSnapshot:(NSDictionary *)snapshot current:(BOOL)current {
    _snapshot = snapshot;
    NSString *identifier = snapshot[@"idfv"];
    self.accessibilityIdentifier = [@"backup.snapshot." stringByAppendingString:identifier];
    _current.hidden = !current;
    _title.text = snapshot[@"title"];
    BOOL phone = SHDWBackupPhoneOwned(snapshot);
    _owner.image = SHDWSymbol(phone ? @"iphone" : @"desktopcomputer", 12);
    _owner.tintColor = phone ? SHDWAccent() : UIColor.secondaryLabelColor;
    _owner.accessibilityLabel = SHDWText(phone ? @"Controlled by phone" : @"Controlled by RV");
    _owner.accessibilityIdentifier = [@"backup.owner." stringByAppendingString:identifier];
    _region.text = SHDWBackupRegionIndicator(snapshot);
    _region.hidden = !_region.text.length;
    _region.accessibilityIdentifier = _region.hidden ? nil : [@"backup.region." stringByAppendingString:identifier];
    _digest.text = Abbreviate(snapshot[@"digest"]);
    _ordered.accessibilityIdentifier = [@"backup.ordered-at." stringByAppendingString:identifier];
    [self updateDates];

    NSString *status = snapshot[@"businessStatus"] ?: @"unset";
    BOOL hasStatus = ![status isEqual:@"unset"];
    NSString *title = SHDWBackupBusinessStatusTitle(status);
    [_businessButton setTitle:hasStatus ? title : @"" forState:UIControlStateNormal];
    [_businessButton setTitleColor:BusinessColor(status) forState:UIControlStateNormal];
    _businessWidth.constant = hasStatus ? TextWidth(title, _businessButton.titleLabel.font) : 22;
    _businessButton.enabled = phone && ![snapshot[@"unavailable"] boolValue] && ![snapshot[@"restorePending"] boolValue];
    _businessButton.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", SHDWText(@"Edit business status"), title];
    _businessButton.accessibilityIdentifier = [@"backup.business." stringByAppendingString:identifier];
    _actionsButton.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", snapshot[@"title"], SHDWText(@"Backup actions")];
    _actionsButton.accessibilityIdentifier = [@"backup.actions." stringByAppendingString:identifier];
}

@end
