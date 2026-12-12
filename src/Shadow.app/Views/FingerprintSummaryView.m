#import "FingerprintSummaryView.h"
#import "Appearance/Theme.h"
#import "Services/RegionPresentation.h"
#import <Shadow/FingerprintGPS.h>
#include <math.h>
@interface SHDWFingerprintSummaryView ()
@property(nonatomic, strong) UILabel *updatedAt;
@property(nonatomic, strong) UILabel *value;
@property(nonatomic, strong) UILabel *tlsIcon;
@property(nonatomic, strong) UIButton *gpsButton;
@property(nonatomic, strong) UIView *gpsBadge;
@property(nonatomic, strong) UIActivityIndicatorView *gpsSpinner;
@property(nonatomic) BOOL gpsRefreshAllowed;
@property(nonatomic, strong) UIControl *details;
@property(nonatomic, strong) UIButton *cleanup;
@end
@implementation SHDWFingerprintSummaryView
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = UIColor.whiteColor; self.layer.cornerRadius = 20;
        self.isAccessibilityElement = NO;
        _details = [UIControl new]; _details.accessibilityIdentifier = @"home.fingerprint-details"; _details.isAccessibilityElement = YES; _details.accessibilityTraits = UIAccessibilityTraitButton; [_details addTarget:self action:@selector(detailsTapped) forControlEvents:UIControlEventTouchUpInside];
        _cleanup = [UIButton buttonWithType:UIButtonTypeSystem]; _cleanup.accessibilityIdentifier = @"home.cleanup"; [_cleanup addTarget:self action:@selector(cleanupPressed) forControlEvents:UIControlEventTouchUpInside];
        for (UIView *row in @[_details, _cleanup]) { row.translatesAutoresizingMaskIntoConstraints = NO; [self addSubview:row]; }
        UIView *line = [UIView new]; line.backgroundColor = UIColor.separatorColor; line.alpha = 0.35; line.translatesAutoresizingMaskIntoConstraints = NO; [self addSubview:line];
        UIImageView *broom = [[UIImageView alloc] initWithImage:SHDWSymbol(@"sparkles", 23)]; broom.tintColor = SHDWAccent(); broom.contentMode = UIViewContentModeScaleAspectFit;
        UILabel *cleanupLabel = [UILabel new]; cleanupLabel.text = SHDWText(@"Clean application data"); cleanupLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody]; cleanupLabel.textColor = SHDWInk(); cleanupLabel.adjustsFontForContentSizeCategory = YES;
        UIImageView *cleanupArrow = [[UIImageView alloc] initWithImage:SHDWSymbol(@"chevron.right", 15)]; cleanupArrow.tintColor = SHDWAccent(); cleanupArrow.contentMode = UIViewContentModeScaleAspectFit;
        for (UIView *part in @[broom, cleanupLabel, cleanupArrow]) { part.translatesAutoresizingMaskIntoConstraints = NO; part.userInteractionEnabled = NO; [_cleanup addSubview:part]; }
        _cleanup.accessibilityLabel = cleanupLabel.text;
        [NSLayoutConstraint activateConstraints:@[[_details.leadingAnchor constraintEqualToAnchor:self.leadingAnchor], [_details.trailingAnchor constraintEqualToAnchor:self.trailingAnchor], [_details.topAnchor constraintEqualToAnchor:self.topAnchor], [_details.heightAnchor constraintGreaterThanOrEqualToConstant:76], [line.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:18], [line.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-18], [line.topAnchor constraintEqualToAnchor:_details.bottomAnchor], [line.heightAnchor constraintEqualToConstant:0.5], [_cleanup.topAnchor constraintEqualToAnchor:line.bottomAnchor], [_cleanup.leadingAnchor constraintEqualToAnchor:self.leadingAnchor], [_cleanup.trailingAnchor constraintEqualToAnchor:self.trailingAnchor], [_cleanup.bottomAnchor constraintEqualToAnchor:self.bottomAnchor], [_cleanup.heightAnchor constraintEqualToAnchor:_details.heightAnchor], [broom.leadingAnchor constraintEqualToAnchor:_cleanup.leadingAnchor constant:18], [broom.widthAnchor constraintEqualToConstant:26], [broom.heightAnchor constraintEqualToConstant:26], [broom.centerYAnchor constraintEqualToAnchor:_cleanup.centerYAnchor], [cleanupLabel.leadingAnchor constraintEqualToAnchor:broom.trailingAnchor constant:14], [cleanupLabel.centerYAnchor constraintEqualToAnchor:_cleanup.centerYAnchor], [cleanupLabel.topAnchor constraintGreaterThanOrEqualToAnchor:_cleanup.topAnchor constant:14], [cleanupLabel.bottomAnchor constraintLessThanOrEqualToAnchor:_cleanup.bottomAnchor constant:-14], [cleanupArrow.trailingAnchor constraintEqualToAnchor:_cleanup.trailingAnchor constant:-18], [cleanupArrow.widthAnchor constraintEqualToConstant:12], [cleanupArrow.heightAnchor constraintEqualToConstant:18], [cleanupArrow.centerYAnchor constraintEqualToAnchor:_cleanup.centerYAnchor], [cleanupLabel.trailingAnchor constraintLessThanOrEqualToAnchor:cleanupArrow.leadingAnchor constant:-12]]];
        UILabel *value = [UILabel new]; self.value = value; value.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody]; value.textColor = SHDWInk(); value.adjustsFontForContentSizeCategory = YES;
        UIImageView *icon = [[UIImageView alloc] initWithImage:SHDWSymbol(@"slider.horizontal.3", 24)]; icon.tintColor = SHDWAccent(); icon.contentMode = UIViewContentModeScaleAspectFit;
        UIImageView *chevron = [[UIImageView alloc] initWithImage:SHDWSymbol(@"chevron.right", 15)]; chevron.tintColor = SHDWAccent(); chevron.contentMode = UIViewContentModeScaleAspectFit;
        _updatedAt = [UILabel new]; _updatedAt.font = [UIFont monospacedSystemFontOfSize:9 weight:UIFontWeightRegular]; _updatedAt.textColor = UIColor.secondaryLabelColor;
        _updatedAt.numberOfLines = 1; _updatedAt.adjustsFontSizeToFitWidth = YES; _updatedAt.minimumScaleFactor = 0.8;
        UIImageView *clock = [[UIImageView alloc] initWithImage:SHDWSymbol(@"clock", 10)]; clock.tintColor = UIColor.secondaryLabelColor; clock.contentMode = UIViewContentModeScaleAspectFit;
        UIStackView *time = [[UIStackView alloc] initWithArrangedSubviews:@[clock, _updatedAt]]; time.spacing = 4; time.alignment = UIStackViewAlignmentCenter;
        [NSLayoutConstraint activateConstraints:@[[clock.widthAnchor constraintEqualToConstant:10], [clock.heightAnchor constraintEqualToConstant:12]]];
        _tlsIcon = [UILabel new]; _tlsIcon.text = @"TLS";
        _tlsIcon.font = [UIFont monospacedSystemFontOfSize:9 weight:UIFontWeightSemibold];
        _tlsIcon.textAlignment = NSTextAlignmentCenter; _tlsIcon.textColor = SHDWAccent();
        _tlsIcon.backgroundColor = [SHDWAccent() colorWithAlphaComponent:0.09];
        _tlsIcon.layer.cornerRadius = 3; _tlsIcon.clipsToBounds = YES;
        _tlsIcon.hidden = YES; _tlsIcon.accessibilityIdentifier = @"home.tls-enabled";
        NSLayoutConstraint *tlsWidth = [_tlsIcon.widthAnchor constraintEqualToConstant:26]; tlsWidth.priority = UILayoutPriorityDefaultHigh;
        [NSLayoutConstraint activateConstraints:@[tlsWidth, [_tlsIcon.heightAnchor constraintEqualToConstant:14]]];
        _gpsButton = [UIButton buttonWithType:UIButtonTypeCustom];
        _gpsButton.hidden = YES; _gpsButton.accessibilityIdentifier = @"home.refresh-gps";
        _gpsButton.accessibilityLabel = SHDWText(@"Refresh GPS");
        [_gpsButton addTarget:self action:@selector(gpsPressed) forControlEvents:UIControlEventTouchUpInside];
        _gpsBadge = [UIView new]; _gpsBadge.backgroundColor = _tlsIcon.backgroundColor;
        _gpsBadge.layer.cornerRadius = 3; _gpsBadge.clipsToBounds = YES;
        UILabel *gpsText = [UILabel new]; gpsText.text = @"GPS"; gpsText.font = _tlsIcon.font; gpsText.textColor = SHDWAccent();
        UIImageView *gpsRefreshIcon = [[UIImageView alloc] initWithImage:SHDWSymbol(@"arrow.clockwise", 9)];
        gpsRefreshIcon.tintColor = SHDWAccent(); gpsRefreshIcon.contentMode = UIViewContentModeScaleAspectFit;
        for(UIView *part in @[gpsText, gpsRefreshIcon]) { part.translatesAutoresizingMaskIntoConstraints = NO; [_gpsBadge addSubview:part]; }
        [NSLayoutConstraint activateConstraints:@[[gpsText.leadingAnchor constraintEqualToAnchor:_gpsBadge.leadingAnchor constant:4],
            [gpsText.centerYAnchor constraintEqualToAnchor:_gpsBadge.centerYAnchor],
            [gpsRefreshIcon.leadingAnchor constraintGreaterThanOrEqualToAnchor:gpsText.trailingAnchor constant:3],
            [gpsRefreshIcon.trailingAnchor constraintEqualToAnchor:_gpsBadge.trailingAnchor constant:-4],
            [gpsRefreshIcon.centerYAnchor constraintEqualToAnchor:_gpsBadge.centerYAnchor],
            [gpsRefreshIcon.widthAnchor constraintEqualToConstant:9], [gpsRefreshIcon.heightAnchor constraintEqualToConstant:9]]];
        _gpsSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        _gpsSpinner.color = SHDWAccent(); _gpsSpinner.hidesWhenStopped = YES;
        for(UIView *part in @[_gpsBadge, _gpsSpinner]) { part.translatesAutoresizingMaskIntoConstraints = NO; part.userInteractionEnabled = NO; [_gpsButton addSubview:part]; }
        NSLayoutConstraint *gpsWidth = [_gpsButton.widthAnchor constraintEqualToConstant:44]; gpsWidth.priority = UILayoutPriorityDefaultHigh;
        NSLayoutConstraint *gpsHeight = [_gpsButton.heightAnchor constraintEqualToAnchor:_gpsBadge.heightAnchor];
        gpsHeight.priority = UILayoutPriorityDefaultHigh;
        [NSLayoutConstraint activateConstraints:@[gpsWidth, gpsHeight,
            [_gpsBadge.widthAnchor constraintEqualToConstant:40], [_gpsBadge.heightAnchor constraintEqualToConstant:14],
            [_gpsBadge.centerXAnchor constraintEqualToAnchor:_gpsButton.centerXAnchor], [_gpsBadge.centerYAnchor constraintEqualToAnchor:_gpsButton.centerYAnchor],
            [_gpsSpinner.centerXAnchor constraintEqualToAnchor:_gpsButton.centerXAnchor], [_gpsSpinner.centerYAnchor constraintEqualToAnchor:_gpsButton.centerYAnchor]]];
        self.accessibilityElements = @[_details, _gpsButton, _cleanup];
        UIStackView *version = [[UIStackView alloc] initWithArrangedSubviews:@[value, _tlsIcon, _gpsButton]]; version.spacing = 6; version.alignment = UIStackViewAlignmentCenter;
        UIStackView *labels = [[UIStackView alloc] initWithArrangedSubviews:@[version, time]]; labels.axis = UILayoutConstraintAxisVertical; labels.spacing = 5; labels.alignment = UIStackViewAlignmentLeading;
        for (UIView *view in @[icon, labels, chevron]) { view.translatesAutoresizingMaskIntoConstraints = NO; view.userInteractionEnabled = view == labels; [self.details addSubview:view]; }
        [NSLayoutConstraint activateConstraints:@[[icon.leadingAnchor constraintEqualToAnchor:self.details.leadingAnchor constant:18], [icon.widthAnchor constraintEqualToConstant:26], [icon.heightAnchor constraintEqualToConstant:26], [icon.centerYAnchor constraintEqualToAnchor:self.details.centerYAnchor], [labels.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:14], [labels.centerYAnchor constraintEqualToAnchor:self.details.centerYAnchor], [labels.topAnchor constraintGreaterThanOrEqualToAnchor:self.details.topAnchor constant:14], [labels.bottomAnchor constraintLessThanOrEqualToAnchor:self.details.bottomAnchor constant:-14], [chevron.trailingAnchor constraintEqualToAnchor:self.details.trailingAnchor constant:-18], [chevron.widthAnchor constraintEqualToConstant:12], [chevron.heightAnchor constraintEqualToConstant:18], [chevron.centerYAnchor constraintEqualToAnchor:self.details.centerYAnchor], [labels.trailingAnchor constraintLessThanOrEqualToAnchor:chevron.leadingAnchor constant:-12]]];
        [self showUpdatedAt:nil];
    } return self;
}
- (void)showSystemVersion:(NSString *)version region:(NSString *)region tlsEnabled:(BOOL)tlsEnabled {
    NSString *indicator = SHDWRegionIndicator(region);
    self.value.text = indicator.length ? [NSString stringWithFormat:@"%@ · %@", version, indicator] : version;
    self.tlsIcon.hidden = !tlsEnabled;
    self.details.accessibilityValue = tlsEnabled ? SHDWText(@"TLS fingerprint") : nil;
    self.details.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", self.value.text, self.updatedAt.text ?: @"—"];
}
- (void)showUpdatedAt:(NSNumber *)timestamp {
    [self showUpdatedAt:timestamp GPS:nil];
}
- (void)showUpdatedAt:(NSNumber *)timestamp GPS:(NSDictionary *)gps {
    [self showUpdatedAt:timestamp GPS:gps highlighted:NO];
}
- (void)showUpdatedAt:(NSNumber *)timestamp GPS:(NSDictionary *)gps highlighted:(BOOL)highlighted {
    NSString *text = @"—";
    if ([timestamp isKindOfClass:NSNumber.class] && isfinite(timestamp.doubleValue) && timestamp.doubleValue > 0) {
        NSDateFormatter *format = [NSDateFormatter new]; format.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"]; format.dateFormat = @"yyyy-MM-dd HH:mm:ss";
        text = [format stringFromDate:[NSDate dateWithTimeIntervalSince1970:timestamp.doubleValue]];
    }
    NSMutableAttributedString *line = [[NSMutableAttributedString alloc] initWithString:text];
    if([gps isKindOfClass:NSDictionary.class] && SHDWGPSCoordinatesValid(gps[@"Latitude"], gps[@"Longitude"])) {
        [line appendAttributedString:[[NSAttributedString alloc] initWithString:@"  "]];
        UIColor *locationColor = highlighted ? SHDWAccent() : UIColor.secondaryLabelColor;
        NSTextAttachment *location = [NSTextAttachment new];
        location.image = [SHDWSymbol(@"location", 10) imageWithTintColor:locationColor renderingMode:UIImageRenderingModeAlwaysOriginal];
        location.bounds = CGRectMake(0, -2, 10, 10);
        [line appendAttributedString:[NSAttributedString attributedStringWithAttachment:location]];
        NSString *coordinates = [NSString stringWithFormat:@" %.4f, %.4f", [gps[@"Latitude"] doubleValue], [gps[@"Longitude"] doubleValue]];
        [line appendAttributedString:[[NSAttributedString alloc] initWithString:coordinates attributes:@{NSForegroundColorAttributeName:locationColor}]];
        text = [text stringByAppendingFormat:@", GPS%@", coordinates];
    }
    self.updatedAt.attributedText = line;
    self.details.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", self.value.text ?: @"", text];
}

- (void)detailsTapped { [self sendActionsForControlEvents:UIControlEventTouchUpInside]; }
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if(!hit) return nil;
    if(!self.gpsButton.hidden) {
        CGPoint local = [self.gpsButton convertPoint:point fromView:self];
        CGRect bounds = self.gpsButton.bounds;
        CGRect target = CGRectInset(bounds,
            -MAX(0, (44 - CGRectGetWidth(bounds)) / 2),
            -MAX(0, (44 - CGRectGetHeight(bounds)) / 2));
        if(CGRectContainsPoint(target, local))
            return self.gpsButton.enabled ? self.gpsButton : nil;
    }
    return [hit isDescendantOfView:self.details] ? self.details : hit;
}
- (void)cleanupPressed { if (self.cleanupTapped) self.cleanupTapped(); }
- (void)gpsPressed { if(self.enabled && self.gpsRefreshAllowed && self.gpsTapped) self.gpsTapped(); }
- (void)showGPSEnabled:(BOOL)enabled refreshAllowed:(BOOL)allowed working:(BOOL)working {
    self.gpsButton.hidden = !enabled;
    self.gpsRefreshAllowed = allowed && !working;
    self.gpsButton.enabled = self.enabled && self.gpsRefreshAllowed;
    self.gpsBadge.hidden = working;
    self.gpsBadge.alpha = allowed ? 1 : 0.4;
    self.gpsButton.accessibilityValue = working ? SHDWText(@"Refreshing GPS…") : nil;
    if(working) [self.gpsSpinner startAnimating]; else [self.gpsSpinner stopAnimating];
}
- (void)setEnabled:(BOOL)enabled { [super setEnabled:enabled]; self.details.enabled = enabled; self.cleanup.enabled = enabled; self.gpsButton.enabled = enabled && self.gpsRefreshAllowed; }
@end
