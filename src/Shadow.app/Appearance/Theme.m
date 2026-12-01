#import "Theme.h"
#include <math.h>
#import "Services/Language.h"
#import "Services/RegionPresentation.h"
#import "Views/SheetViewController.h"
UIColor *SHDWBackground(void) { return [UIColor colorWithRed:245/255.0 green:246/255.0 blue:243/255.0 alpha:1]; }
UIColor *SHDWInk(void) { return [UIColor colorWithRed:32/255.0 green:41/255.0 blue:45/255.0 alpha:1]; }
UIColor *SHDWAccent(void) { return [UIColor colorWithRed:40/255.0 green:124/255.0 blue:115/255.0 alpha:1]; }
UIColor *SHDWDestructiveColor(void) { return [UIColor colorWithRed:0.79 green:0.34 blue:0.29 alpha:1]; }
NSString *SHDWText(NSString *key) { return SHDWLocalizedText(key); }
const CGFloat SHDWPageTopSpacing = 12;
void SHDWConfigureSettingsTable(UITableView *tableView) {
    tableView.tableHeaderView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 1, SHDWPageTopSpacing)];
    tableView.sectionHeaderHeight = 0.01;
    tableView.estimatedSectionHeaderHeight = 0.01;
    if (@available(iOS 15.0, *)) tableView.sectionHeaderTopPadding = 0;
}
UIImage *SHDWSymbol(NSString *name, CGFloat size) {
    if (@available(iOS 13.0, *)) return [UIImage systemImageNamed:name withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:size weight:UIImageSymbolWeightRegular]];
    return nil;
}
UIImage *SHDWIPSwitchSymbol(CGFloat size) {
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(size, size)];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        (void)context; [UIColor.blackColor setStroke]; CGPoint center = CGPointMake(size / 2, size / 2); CGFloat radius = size * 0.40;
        UIBezierPath *path = [UIBezierPath bezierPath]; path.lineWidth = size / 20; path.lineCapStyle = kCGLineCapRound; path.lineJoinStyle = kCGLineJoinRound;
        for (NSUInteger i = 0; i < 2; i++) {
            CGFloat rotation = (CGFloat)i * 180;
            CGFloat start = (-65.0 + rotation) * M_PI / 180, end = (85.0 + rotation) * M_PI / 180;
            [path moveToPoint:CGPointMake(center.x + radius * cos(start), center.y + radius * sin(start))];
            [path addArcWithCenter:center radius:radius startAngle:start endAngle:end clockwise:YES];
            CGPoint tip = CGPointMake(center.x + radius * cos(end), center.y + radius * sin(end));
            CGFloat dx = -sin(end), dy = cos(end), length = size * 0.14, width = size * 0.085;
            [path moveToPoint:CGPointMake(tip.x - dx * length + dy * width, tip.y - dy * length - dx * width)]; [path addLineToPoint:tip];
            [path addLineToPoint:CGPointMake(tip.x - dx * length - dy * width, tip.y - dy * length + dx * width)];
        }
        [path stroke];
        NSDictionary *attributes = @{NSFontAttributeName:[UIFont systemFontOfSize:size * 0.42 weight:UIFontWeightSemibold], NSForegroundColorAttributeName:UIColor.blackColor};
        CGSize text = [@"IP" sizeWithAttributes:attributes]; [@"IP" drawAtPoint:CGPointMake((size - text.width) / 2, (size - text.height) / 2) withAttributes:attributes];
    }];
    return [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}
UIImage *SHDWRegionFilterSymbol(NSString *region) {
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(24, 24)];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        (void)context;
        [[SHDWSymbol(@"globe", 17) imageWithTintColor:SHDWAccent() renderingMode:UIImageRenderingModeAlwaysOriginal] drawInRect:CGRectMake(1, 1, 18, 18)];
        [SHDWBackground() setFill]; [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(9, 11, 15, 13) cornerRadius:3] fill];
        NSString *indicator = SHDWRegionIndicator(region);
        if (indicator.length) {
            NSDictionary *attributes = @{NSFontAttributeName:[UIFont systemFontOfSize:12], NSForegroundColorAttributeName:SHDWAccent()};
            CGSize text = [indicator sizeWithAttributes:attributes];
            [indicator drawAtPoint:CGPointMake(16.5 - text.width / 2, 17 - text.height / 2) withAttributes:attributes];
        } else {
            [[SHDWSymbol(@"line.3.horizontal.decrease", 10) imageWithTintColor:SHDWAccent() renderingMode:UIImageRenderingModeAlwaysOriginal] drawInRect:CGRectMake(11, 14, 12, 8)];
        }
    }];
    return [image imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}
void SHDWShowError(UIViewController *controller, NSError *error) {
    SHDWPresentMessageSheet(controller, SHDWText(@"Operation failed"), error.localizedDescription ?: SHDWText(@"Try again"));
}
