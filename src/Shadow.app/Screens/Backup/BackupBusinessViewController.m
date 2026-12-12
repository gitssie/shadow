#import "BackupBusinessViewController.h"
#import "Services/BackupPresentation.h"
#import "Services/InstalledApplications.h"
#import "Services/OperationCoordinator.h"
#import "Appearance/Theme.h"
#import "../../../../sdk/AppState/SHDWAppStateBusiness.h"

static UIButton *BusinessActionButton(NSString *title, NSString *symbol, id target, SEL action, BOOL primary) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    UIButtonConfiguration *configuration = [UIButtonConfiguration plainButtonConfiguration];
    UIFont *font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:[UIFont systemFontOfSize:13 weight:UIFontWeightMedium]];
    configuration.attributedTitle = [[NSAttributedString alloc] initWithString:title attributes:@{NSFontAttributeName:font}];
    configuration.image = SHDWSymbol(symbol, 14); configuration.imagePadding = 6;
    configuration.contentInsets = NSDirectionalEdgeInsetsMake(8, 10, 8, 10);
    configuration.baseForegroundColor = primary ? UIColor.whiteColor : SHDWInk();
    configuration.background.backgroundColor = primary ? SHDWAccent() : UIColor.systemGray5Color;
    configuration.background.cornerRadius = 10; configuration.cornerStyle = UIButtonConfigurationCornerStyleFixed;
    button.configuration = configuration; button.titleLabel.adjustsFontForContentSizeCategory = YES;
    button.accessibilityLabel = title; [button.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [button addTarget:target action:action forControlEvents:UIControlEventTouchUpInside]; return button;
}

static NSArray<NSString *> *EditableBusinessStatuses(void) {
    NSMutableArray *statuses = [SHDWAppStateBusinessStatuses() mutableCopy];
    [statuses removeObject:@"unset"];
    return statuses;
}

@interface SHDWBackupBusinessViewController () <UITextViewDelegate>
@property(nonatomic, strong) SHDWInstalledApplication *application;
@property(nonatomic, copy) NSDictionary *snapshot;
@property(nonatomic, copy) NSString *businessStatus;
@property(nonatomic, strong) NSMutableArray<UIButton *> *statusButtons;
@property(nonatomic, strong) UISwitch *hasOrderDate;
@property(nonatomic, strong) UIDatePicker *orderDate;
@property(nonatomic, strong) UITextView *noteField;
@property(nonatomic, strong) NSLayoutConstraint *noteHeight;
@property(nonatomic, strong) UILabel *errorLabel;
@property(nonatomic, strong) UIButton *saveButton;
@property(nonatomic) BOOL suggestedOrderDate;
@property(nonatomic) BOOL finishing;
@end

@implementation SHDWBackupBusinessViewController
- (instancetype)initWithApplication:(SHDWInstalledApplication *)application snapshot:(NSDictionary *)snapshot {
    if ((self = [super init])) {
        _application = application; _snapshot = [snapshot copy];
        NSString *status = snapshot[@"businessStatus"];
        _businessStatus = [SHDWAppStateBusinessStatuses() containsObject:status ?: @""] ? [status copy] : @"unset";
    }
    return self;
}
- (UILabel *)fieldLabel:(NSString *)text {
    UILabel *label = [UILabel new]; label.text = SHDWText(text); label.textColor = UIColor.secondaryLabelColor;
    label.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption1] scaledFontForFont:[UIFont systemFontOfSize:11]];
    label.adjustsFontForContentSizeCategory = YES; label.numberOfLines = 0; return label;
}
- (void)viewDidLoad {
    self.sheetTitle = SHDWText(@"Edit business status"); self.sheetIcon = [SHDWInstalledApplications iconForApplication:self.application];
    [super viewDidLoad]; self.contentStack.spacing = 8; self.view.accessibilityIdentifier = @"backup.business-sheet";
    UILabel *name = [self fieldLabel:@""]; name.text = self.snapshot[@"title"] ?: @""; [self.contentStack addArrangedSubview:name];
    UIStackView *card = [UIStackView new]; card.axis = UILayoutConstraintAxisVertical; card.spacing = 8;
    card.backgroundColor = UIColor.whiteColor; card.layer.cornerRadius = 12; card.layoutMarginsRelativeArrangement = YES; card.layoutMargins = UIEdgeInsetsMake(10, 12, 10, 12);
    self.statusButtons = [NSMutableArray new]; NSArray *statuses = EditableBusinessStatuses();
    for (NSUInteger first = 0; first < statuses.count; first += 3) {
        UIStackView *choices = [UIStackView new]; choices.axis = UILayoutConstraintAxisHorizontal; choices.spacing = 6; choices.distribution = UIStackViewDistributionFillEqually;
        for (NSUInteger index = first; index < MIN(first + 3, statuses.count); index++) {
            NSString *status = statuses[index];
            UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom]; button.tag = index;
            [button setTitle:SHDWBackupBusinessStatusTitle(status) forState:UIControlStateNormal];
            button.titleLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption1] scaledFontForFont:[UIFont systemFontOfSize:11 weight:UIFontWeightMedium]];
            button.titleLabel.adjustsFontForContentSizeCategory = YES; button.titleLabel.numberOfLines = 2; button.titleLabel.textAlignment = NSTextAlignmentCenter;
            UIButtonConfiguration *configuration = [UIButtonConfiguration plainButtonConfiguration];
            configuration.attributedTitle = [[NSAttributedString alloc] initWithString:SHDWBackupBusinessStatusTitle(status) attributes:@{NSFontAttributeName:button.titleLabel.font}];
            configuration.contentInsets = NSDirectionalEdgeInsetsMake(4, 4, 4, 4); configuration.cornerStyle = UIButtonConfigurationCornerStyleFixed; configuration.background.cornerRadius = 9; button.configuration = configuration;
            button.accessibilityIdentifier = [@"backup.business.status." stringByAppendingString:status];
            [button addTarget:self action:@selector(selectStatus:) forControlEvents:UIControlEventTouchUpInside];
            [button.heightAnchor constraintGreaterThanOrEqualToConstant:32].active = YES;
            [choices addArrangedSubview:button]; [self.statusButtons addObject:button];
        }
        while (choices.arrangedSubviews.count < 3) [choices addArrangedSubview:[UIView new]];
        [card addArrangedSubview:choices];
    }
    UILabel *dateLabel = [self fieldLabel:@"Order date"];
    self.hasOrderDate = [UISwitch new]; self.hasOrderDate.onTintColor = SHDWAccent(); self.hasOrderDate.accessibilityLabel = SHDWText(@"Order date"); self.hasOrderDate.accessibilityIdentifier = @"backup.business.has-order-date";
    self.hasOrderDate.on = [self.snapshot[@"orderedAt"] isKindOfClass:NSDate.class];
    [self.hasOrderDate addTarget:self action:@selector(dateEnabledChanged) forControlEvents:UIControlEventValueChanged];
    UIStackView *dateRow = [[UIStackView alloc] initWithArrangedSubviews:@[dateLabel, self.hasOrderDate]]; dateRow.alignment = UIStackViewAlignmentCenter; dateRow.spacing = 12;
    [self.hasOrderDate setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal]; [card addArrangedSubview:dateRow];
    self.orderDate = [UIDatePicker new]; self.orderDate.datePickerMode = UIDatePickerModeDateAndTime; self.orderDate.preferredDatePickerStyle = UIDatePickerStyleCompact;
    self.orderDate.minuteInterval = 1; self.orderDate.tintColor = SHDWAccent(); self.orderDate.accessibilityLabel = SHDWText(@"Order date"); self.orderDate.accessibilityIdentifier = @"backup.business.order-date";
    self.orderDate.date = self.hasOrderDate.on ? self.snapshot[@"orderedAt"] : NSDate.date; self.orderDate.hidden = !self.hasOrderDate.on;
    [card addArrangedSubview:self.orderDate];
    [card addArrangedSubview:[self fieldLabel:@"Business note"]];
    self.noteField = [UITextView new]; self.noteField.text = self.snapshot[@"businessNote"] ?: @"";
    self.noteField.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:[UIFont systemFontOfSize:13]]; self.noteField.adjustsFontForContentSizeCategory = YES;
    self.noteField.textColor = SHDWInk(); self.noteField.tintColor = SHDWAccent(); self.noteField.backgroundColor = UIColor.clearColor; self.noteField.delegate = self;
    self.noteField.textContainerInset = UIEdgeInsetsMake(4, 0, 4, 0); self.noteField.textContainer.lineFragmentPadding = 0;
    self.noteField.accessibilityLabel = SHDWText(@"Business note"); self.noteField.accessibilityIdentifier = @"backup.business.note";
    self.noteHeight = [self.noteField.heightAnchor constraintEqualToConstant:56]; self.noteHeight.active = YES; [card addArrangedSubview:self.noteField];
    [self.contentStack addArrangedSubview:card];
    self.errorLabel = [self fieldLabel:@""]; self.errorLabel.textColor = UIColor.systemRedColor; self.errorLabel.hidden = YES; self.errorLabel.accessibilityIdentifier = @"backup.business.error"; [self.contentStack addArrangedSubview:self.errorLabel];
    UIButton *cancel = BusinessActionButton(SHDWText(@"Cancel"), @"xmark", self, @selector(close), NO); cancel.accessibilityIdentifier = @"backup.business.cancel";
    self.saveButton = BusinessActionButton(SHDWText(@"Save"), @"checkmark", self, @selector(saveBusiness), YES); self.saveButton.accessibilityIdentifier = @"backup.business.save";
    UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[cancel, self.saveButton]]; actions.spacing = 8; actions.distribution = UIStackViewDistributionFillEqually; [self.contentStack addArrangedSubview:actions];
    [self updateStatusButtons];
}
- (void)updateStatusButtons {
    NSArray *statuses = EditableBusinessStatuses();
    for (UIButton *button in self.statusButtons) {
        BOOL selected = [statuses[button.tag] isEqual:self.businessStatus]; button.selected = selected;
        UIButtonConfiguration *configuration = button.configuration;
        configuration.background.backgroundColor = selected ? SHDWAccent() : UIColor.secondarySystemBackgroundColor;
        configuration.baseForegroundColor = selected ? UIColor.whiteColor : SHDWInk(); button.configuration = configuration;
        button.accessibilityTraits = UIAccessibilityTraitButton | (selected ? UIAccessibilityTraitSelected : 0);
    }
}
- (void)selectStatus:(UIButton *)sender {
    NSString *status = EditableBusinessStatuses()[sender.tag];
    self.businessStatus = [self.businessStatus isEqual:status] ? @"unset" : status;
    if ([self.businessStatus isEqual:@"ordered"] && !self.hasOrderDate.on && !self.suggestedOrderDate) {
        self.suggestedOrderDate = YES; self.hasOrderDate.on = YES; self.orderDate.date = NSDate.date; [self dateEnabledChanged];
    }
    [self updateStatusButtons];
}
- (void)dateEnabledChanged {
    if (!self.hasOrderDate.on) self.suggestedOrderDate = YES;
    self.orderDate.hidden = !self.hasOrderDate.on; [self requestSheetLayout];
}
- (void)textViewDidBeginEditing:(UITextView *)textView { [self scrollToView:textView animated:YES]; }
- (void)textViewDidChange:(UITextView *)textView {
    CGFloat width = textView.bounds.size.width; if (width <= 0) return;
    CGFloat height = MIN(112, MAX(56, ceil([textView sizeThatFits:CGSizeMake(width, CGFLOAT_MAX)].height)));
    if (fabs(self.noteHeight.constant - height) > 0.5) { self.noteHeight.constant = height; [self requestSheetLayout]; }
}
- (void)saveBusiness {
    if (self.finishing || [SHDWOperationCoordinator isRunning]) return;
    NSMutableDictionary *business = [@{@"businessStatus":self.businessStatus, @"businessNote":self.noteField.text ?: @""} mutableCopy];
    if (self.hasOrderDate.on) business[@"orderedAt"] = @([self.orderDate.date timeIntervalSince1970]);
    NSString *error = SHDWAppStateBusinessError(business);
    if (error) {
        self.errorLabel.text = SHDWText(error); self.errorLabel.hidden = NO; [self requestSheetLayout]; [self scrollToView:self.errorLabel animated:YES]; UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, self.errorLabel.text); return;
    }
    self.finishing = YES; self.saveButton.enabled = NO; self.view.userInteractionEnabled = NO; [self.view endEditing:YES]; void (^save)(NSDictionary *) = self.save;
    [self dismissViewControllerAnimated:YES completion:^{ if (save && ![SHDWOperationCoordinator isRunning]) save(business); }];
}
@end
