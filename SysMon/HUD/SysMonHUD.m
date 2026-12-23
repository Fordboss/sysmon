#import "SysMonHUD.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>

#pragma mark - 私有接口代理声明（不 import 私有头、不 link 私有框架）

@interface UIWindow (SysMonPrivate)
- (BOOL)_isWindowServerHostingManaged;
- (unsigned int)_contextId;
@end

@interface SBSAccessibilityWindowHostingController : NSObject
- (void)registerWindowWithContextID:(unsigned int)contextId atLevel:(double)level;
@end

/// 关键：不被 Scene 托管，才能交给 SpringBoard 独立托管并显示在其他 App 之上。
@interface SysMonHUDWindow : UIWindow
@end

@implementation SysMonHUDWindow
- (BOOL)_isWindowServerHostingManaged {
    return NO;
}
@end

#pragma mark - 工具

static NSString *SYMFormatSpeed(double bytesPerSec) {
    double v = MAX(0.0, bytesPerSec);
    if (v < 1024.0) {
        return [NSString stringWithFormat:@"%.0f B/s", v];
    }
    v /= 1024.0;
    if (v < 1024.0) {
        return [NSString stringWithFormat:@"%.0f K/s", v];
    }
    v /= 1024.0;
    if (v < 1024.0) {
        return [NSString stringWithFormat:@"%.1f M/s", v];
    }
    return [NSString stringWithFormat:@"%.1f G/s", v / 1024.0];
}

#pragma mark - SysMonHUD

@interface SysMonHUD ()
@property (strong, nonatomic) SysMonHUDWindow *hudWindow;
@property (strong, nonatomic) id hostingController;
@property (strong, nonatomic) UIView *panel;
@property (strong, nonatomic) UILabel *downLabel;
@property (strong, nonatomic) UILabel *upLabel;
@property (strong, nonatomic) UILabel *cpuLabel;
@property (strong, nonatomic) UILabel *memLabel;
@property (copy, nonatomic) NSString *errorText;
@end

@implementation SysMonHUD

+ (BOOL)supported {
    dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices",
           RTLD_LAZY | RTLD_LOCAL);
    return objc_getClass("SBSAccessibilityWindowHostingController") != NULL;
}

+ (instancetype)sharedInstance {
    static SysMonHUD *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[SysMonHUD alloc] init];
    });
    return inst;
}

- (NSString *)lastError {
    return self.errorText ?: @"";
}

- (BOOL)startHUD:(double)opacity {
    [self stopHUD];
    self.errorText = nil;

    id cls = objc_getClass("SBSAccessibilityWindowHostingController");
    if (cls == nil) {
        self.errorText = @"此 iOS 版本无 SBSAccessibilityWindowHostingController";
        return NO;
    }

    CGRect screen = [UIScreen mainScreen].bounds;
    // 约 2×1 cm：112×56 pt，右下角避开 Home 指示条
    CGFloat panelW = 112.0;
    CGFloat panelH = 56.0;
    CGFloat originX = CGRectGetWidth(screen) - panelW - 14.0;
    CGFloat originY = CGRectGetHeight(screen) - panelH - 92.0;

    SysMonHUDWindow *window = [[SysMonHUDWindow alloc] initWithFrame:screen];
    window.backgroundColor = [UIColor clearColor];
    window.opaque = NO;
    window.windowLevel = 10000010.0;
    // 不接收任何触摸，完全不影响其他 App 操作
    window.userInteractionEnabled = NO;

    UIViewController *vc = [[UIViewController alloc] init];
    UIView *root = vc.view;
    root.backgroundColor = [UIColor clearColor];
    root.userInteractionEnabled = NO;
    window.rootViewController = vc;

    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(originX, originY, panelW, panelH)];
    panel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.32];
    panel.layer.cornerRadius = 10.0;
    panel.clipsToBounds = YES;
    panel.alpha = MIN(MAX(opacity, 0.05), 1.0);
    [root addSubview:panel];

    UIFont *font = [UIFont monospacedDigitSystemFontOfSize:9.5 weight:UIFontWeightSemibold];
    UIColor *netColor = [UIColor colorWithRed:1.0 green:0.72 blue:0.38 alpha:1.0];
    UIColor *cpuColor = [UIColor colorWithRed:0.55 green:0.68 blue:1.0 alpha:1.0];
    UIColor *memColor = [UIColor colorWithRed:0.42 green:0.92 blue:0.62 alpha:1.0];

    self.downLabel = [self makeLabelWithFrame:CGRectMake(4, 4, 50, 22) font:font color:netColor];
    self.upLabel   = [self makeLabelWithFrame:CGRectMake(58, 4, 50, 22) font:font color:netColor];
    self.cpuLabel  = [self makeLabelWithFrame:CGRectMake(4, 30, 50, 22) font:font color:cpuColor];
    self.memLabel  = [self makeLabelWithFrame:CGRectMake(58, 30, 50, 22) font:font color:memColor];
    [panel addSubview:self.downLabel];
    [panel addSubview:self.upLabel];
    [panel addSubview:self.cpuLabel];
    [panel addSubview:self.memLabel];

    window.hidden = NO;
    unsigned int contextId = [window _contextId];
    if (contextId == 0) {
        [window makeKeyAndVisible];
        contextId = [window _contextId];
    }
    if (contextId == 0) {
        window.hidden = YES;
        self.errorText = @"无法获取窗口 contextId";
        return NO;
    }

    id controller = [cls new];
    if (controller == nil) {
        window.hidden = YES;
        self.errorText = @"无法创建 SpringBoard 窗口托管控制器";
        return NO;
    }
    [controller registerWindowWithContextID:contextId atLevel:window.windowLevel];

    self.hudWindow = window;
    self.hostingController = controller;
    self.panel = panel;
    return YES;
}

- (UILabel *)makeLabelWithFrame:(CGRect)frame font:(UIFont *)font color:(UIColor *)color {
    UILabel *label = [[UILabel alloc] initWithFrame:frame];
    label.font = font;
    label.textColor = color;
    label.backgroundColor = [UIColor clearColor];
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.6;
    label.lineBreakMode = NSLineBreakByClipping;
    label.layer.shadowColor = [[UIColor blackColor] CGColor];
    label.layer.shadowOffset = CGSizeMake(0, 0.5);
    label.layer.shadowOpacity = 0.8;
    label.text = @"—";
    return label;
}

- (void)stopHUD {
    self.panel.hidden = YES;
    self.hudWindow.hidden = YES;
    self.panel = nil;
    self.downLabel = nil;
    self.upLabel = nil;
    self.cpuLabel = nil;
    self.memLabel = nil;
    self.hudWindow = nil;
    self.hostingController = nil;
}

- (void)setHudOpacity:(double)opacity {
    self.panel.alpha = MIN(MAX(opacity, 0.05), 1.0);
}

- (void)updateCpu:(double)cpu mem:(double)mem down:(double)down up:(double)up {
    if (self.panel == nil || self.panel.hidden) {
        return;
    }
    self.downLabel.text = SYMFormatSpeed(down);
    self.upLabel.text = SYMFormatSpeed(up);
    self.cpuLabel.text = [NSString stringWithFormat:@"CPU %.0f%%", MAX(0.0, cpu * 100.0)];
    self.memLabel.text = [NSString stringWithFormat:@"内存 %.0f%%", MAX(0.0, mem * 100.0)];
}

@end
