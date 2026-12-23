#import "SysMonHUDDaemon.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <notify.h>
#import <spawn.h>
#import <unistd.h>
#import <signal.h>
#import <string.h>
#import <stdlib.h>
#import <stdarg.h>
#import <stdio.h>
#import <fcntl.h>
#import <errno.h>
#import <ifaddrs.h>
#import <sys/socket.h>
#import <net/if.h>
#import <net/if_var.h>
#import <net/if_dl.h>
#import <mach/mach.h>
#import <mach/host_info.h>
#import <mach/vm_page_size.h>
#import <mach-o/dyld.h>

// v1.10：照搬 TrollSpeed 已验证的 HID→UITouch→UIPanGestureRecognizer 拖动链
#import "TS/IOKit+SPI.h"
#import "TS/BackboardServices.h"
#import "TS/UIApplication+Private.h"
#import "TS/UIEvent+Private.h"
#import "TS/UITouch+Private.h"
#import "TS/UITouch-KIFAdditions.h"
#import "TS/AXEventRepresentation.h"
#import "TS/TSEventFetcher.h"

#pragma mark - 私有窗口与托管接口

@interface UIWindow (SysMonDaemonPrivate)
- (unsigned int)_contextId;
- (BOOL)_ignoresHitTest;
@end

@interface SBSAccessibilityWindowHostingController : NSObject
- (void)registerWindowWithContextID:(unsigned int)contextId atLevel:(double)level;
@end

// v1.12：对齐 TrollSpeed 已验证的 UIEventFetcher 安装链（iOS 16 走 _installEventRunLoopSources:）
@interface NSObject (SysMonUIEventSPI)
- (void)_installEventRunLoopSources:(CFRunLoopRef)runLoop;
- (void)setEventFetcherSink:(id)sink;
@end

@interface UIApplication (SysMonDaemonSPI)
- (void)_accessibilityInit;
- (void)__completeAndRunAsPlugin;
@end

#pragma mark - 常量

static NSString *const kDismissNotify = @"com.sysmon.hud.dismiss";
static NSString *const kReloadNotify  = @"com.sysmon.hud.reload";
static NSString *const kPidPath       = @"/var/mobile/Library/Caches/com.sysmon.hud.pid";
static NSString *const kReadyPath     = @"/var/mobile/Library/Caches/com.sysmon.hud.ready";
static NSString *const kLogPath       = @"/var/mobile/Library/Caches/com.sysmon.hud.log";
static NSString *const kPrefsPath     = @"/var/mobile/Library/Preferences/com.sysmon.hud.plist";

static void SysMonDaemonLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    FILE *f = fopen([kLogPath UTF8String], "a");
    if (f) {
        fprintf(f, "%s\n", [msg UTF8String]);
        fclose(f);
    }
}

static void SysMonDaemonSignal(int sig) {
    char buf[64];
    int n = snprintf(buf, sizeof(buf), "SIGNAL %d\n", sig);
    int fd = open([kLogPath UTF8String], O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) { (void)write(fd, buf, (size_t)n); close(fd); }
    _exit(128 + sig);
}

static void SysMonDaemonException(NSException *e) {
    SysMonDaemonLog(@"EXCEPTION %@: %@", [e name], [e reason]);
    _exit(99);
}
static NSString *const kKeyOpacity    = @"opacity";
static NSString *const kKeyOriginX    = @"originX";
static NSString *const kKeyOriginY    = @"originY";

static const CGFloat kPanelW = 112.0;
static const CGFloat kPanelH = 56.0;
static const CGFloat kEdgeMargin = 14.0;
static const CGFloat kBottomMargin = 92.0;

#pragma mark - 私有窗口与应用类

@interface SysMonDaemonApplication : UIApplication
@end

@implementation SysMonDaemonApplication
// 与 TrollSpeed HUDMainApplication 一致：安装 UIEventDispatcher 的事件 runloop source
// 和 UIEventFetcher，否则插件进程的 UIApplication 无法进入正常的事件循环。
- (instancetype)init {
    if (self = [super init]) {
        @try {
            id dispatcher = [self valueForKey:@"eventDispatcher"];
            if ([dispatcher respondsToSelector:@selector(_installEventRunLoopSources:)]) {
                [dispatcher _installEventRunLoopSources:CFRunLoopGetMain()];
            }
            Class fetcherCls = objc_getClass("UIEventFetcher");
            if (dispatcher && fetcherCls) {
                id fetcher = [[fetcherCls alloc] init];
                [dispatcher setValue:fetcher forKey:@"eventFetcher"];
                if ([fetcher respondsToSelector:@selector(setEventFetcherSink:)]) {
                    [fetcher setEventFetcherSink:dispatcher];
                } else {
                    [fetcher setValue:dispatcher forKey:@"eventFetcherSink"];
                }
                [self setValue:fetcher forKey:@"eventFetcher"];
            }
        } @catch (NSException *e) {
            // 极端系统版本差异时忽略，不让 daemon 因事件链初始化失败而直接退出
        }
    }
    return self;
}
@end

@interface SysMonDaemonDelegate : NSObject <UIApplicationDelegate>
@end

@interface SysMonDaemonWindow : UIWindow
@end

@implementation SysMonDaemonWindow
- (BOOL)_isWindowServerHostingManaged { return NO; }
+ (BOOL)_isSystemWindow { return YES; }
// v1.11：绝不能重写 _isSecure / _shouldCreateContextAsSecure 为 YES。
// secure 窗口会被 SpringBoard 当不透明安全层合成，把半透明背景压成实心黑块；
// v1.7 已真机验证真透明的 HUD 窗口没有这两项重写。
// v1.16：主进程兜底改成等大小窗口，窗口本身可以放行 hitTest，
// 因为它的范围就只有面板大小，不会再吃掉整屏触摸。
- (BOOL)_ignoresHitTest { return NO; }
@end

/// v1.15：主进程兜底 HUD 的全屏 rootView。
/// 它是 clearColor 但覆盖全屏，若照常参与 hitTest 会把整屏触摸都吃掉，
/// 用户切到别的 App 就点不动了。这里只在「面板矩形」内放行触摸，其余全部穿透。
@interface SysMonDaemonRootView : UIView
@property (assign, nonatomic) CGRect interactiveRect;
@end

@implementation SysMonDaemonRootView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (CGRectIsEmpty(self.interactiveRect) || !CGRectContainsPoint(self.interactiveRect, point)) {
        return nil;  // 面板以外：完全穿透，不拦截任何触摸
    }
    return [super hitTest:point withEvent:event];
}
@end

#pragma mark - 共享配置（主 App 与守护进程都读写同一 plist）

static NSMutableDictionary *SysMonLoadPrefs(void) {
    NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithContentsOfFile:kPrefsPath];
    if (!dict) dict = [NSMutableDictionary dictionary];
    return dict;
}

static void SysMonSavePrefs(NSMutableDictionary *dict) {
    [dict writeToFile:kPrefsPath atomically:YES];
}

static double SysMonPrefOpacity(void) {
    NSNumber *v = SysMonLoadPrefs()[kKeyOpacity];
    double d = v ? v.doubleValue : 1.0;
    if (d < 0.15) d = 0.15;
    if (d > 1.0) d = 1.0;
    return 0.35 + (d - 0.15) / 0.85 * 0.65;
}

static CGPoint SysMonPrefOrigin(CGRect screen) {
    NSDictionary *dict = SysMonLoadPrefs();
    NSNumber *nx = dict[kKeyOriginX];
    NSNumber *ny = dict[kKeyOriginY];
    CGFloat x = nx ? nx.doubleValue : (CGRectGetWidth(screen) - kPanelW - kEdgeMargin);
    CGFloat y = ny ? ny.doubleValue : (CGRectGetHeight(screen) - kPanelH - kBottomMargin);
    x = MIN(MAX(x, 4.0), CGRectGetWidth(screen) - kPanelW - 4.0);
    y = MIN(MAX(y, 52.0), CGRectGetHeight(screen) - kPanelH - 8.0);
    return CGPointMake(x, y);
}

#pragma mark - 采样（Swift 版的 Objective-C 移植，完全独立，不依赖主 App）

static NSString *SysMonFormatSpeed(double bytesPerSec) {
    double v = MAX(0.0, bytesPerSec);
    if (v < 1024.0) return [NSString stringWithFormat:@"%.0f B/s", v];
    v /= 1024.0;
    if (v < 1024.0) return [NSString stringWithFormat:@"%.0f K/s", v];
    v /= 1024.0;
    if (v < 1024.0) return [NSString stringWithFormat:@"%.1f M/s", v];
    return [NSString stringWithFormat:@"%.1f G/s", v / 1024.0];
}

static BOOL SysMonExcludedIF(NSString *name) {
    static NSArray *prefixes = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        prefixes = @[@"lo", @"utun", @"ipsec", @"ppp", @"gif", @"stf", @"awdl", @"llw", @"anpi", @"XHC", @"bridge"];
    });
    for (NSString *p in prefixes) {
        if ([name hasPrefix:p]) return YES;
    }
    return [name containsString:@"."];
}

static void SysMonReadNet(uint64_t *received, uint64_t *sent) {
    *received = 0; *sent = 0;
    struct ifaddrs *head = NULL;
    if (getifaddrs(&head) != 0 || !head) return;
    for (struct ifaddrs *cur = head; cur != NULL; cur = cur->ifa_next) {
        if (!cur->ifa_addr || cur->ifa_addr->sa_family != AF_LINK || !cur->ifa_data) continue;
        NSString *name = [NSString stringWithUTF8String:cur->ifa_name ?: ""];
        if (SysMonExcludedIF(name)) continue;
        struct if_data *data = (struct if_data *)cur->ifa_data;
        uint64_t rcv = (uint64_t)data->ifi_ibytes;
        uint64_t snd = (uint64_t)data->ifi_obytes;
        if (rcv == 0 && snd == 0) continue;
        *received += rcv;
        *sent += snd;
    }
    freeifaddrs(head);
}

static double SysMonReadCPU(void) {
    static host_cpu_load_info_t prev = NULL;
    host_cpu_load_info_data_t info;
    mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
    kern_return_t kr = host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO,
                                       (host_info_t)&info, &count);
    if (kr != KERN_SUCCESS) return -1.0;
    double result = -1.0;
    if (prev) {
        double user   = (double)(info.cpu_ticks[CPU_STATE_USER]   - prev->cpu_ticks[CPU_STATE_USER]);
        double system = (double)(info.cpu_ticks[CPU_STATE_SYSTEM] - prev->cpu_ticks[CPU_STATE_SYSTEM]);
        double nice   = (double)(info.cpu_ticks[CPU_STATE_NICE]   - prev->cpu_ticks[CPU_STATE_NICE]);
        double idle   = (double)(info.cpu_ticks[CPU_STATE_IDLE]   - prev->cpu_ticks[CPU_STATE_IDLE]);
        double total = user + system + nice + idle;
        if (total > 0) result = MIN(MAX((user + system + nice) / total, 0.0), 1.0);
    }
    if (!prev) prev = (host_cpu_load_info_t)calloc(1, sizeof(host_cpu_load_info_data_t));
    memcpy(prev, &info, sizeof(host_cpu_load_info_data_t));
    return result;
}

static double SysMonReadMem(void) {
    vm_statistics64_data_t stats;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    kern_return_t kr = host_statistics64(mach_host_self(), HOST_VM_INFO64,
                                         (host_info_t)&stats, &count);
    if (kr != KERN_SUCCESS) return 0;
    uint64_t page = (uint64_t)vm_kernel_page_size;
    uint64_t total = [NSProcessInfo processInfo].physicalMemory;
    uint64_t used = (uint64_t)stats.active_count * page
                  + (uint64_t)stats.wire_count * page
                  + (uint64_t)stats.compressor_page_count * page;
    uint64_t deductible = (uint64_t)stats.purgeable_count * page
                        + (uint64_t)stats.speculative_count * page;
    used = used > deductible ? used - deductible : 0;
    return total > 0 ? (double)MIN(used, total) / (double)total : 0;
}

#pragma mark - 守护进程状态

@interface SysMonDaemon : NSObject
@property (strong, nonatomic) SysMonDaemonWindow *window;
@property (strong, nonatomic) UIView *panel;
@property (strong, nonatomic) UILabel *downLabel;
@property (strong, nonatomic) UILabel *upLabel;
@property (strong, nonatomic) UILabel *cpuLabel;
@property (strong, nonatomic) UILabel *memLabel;
@property (assign, nonatomic) CGPoint origin;
@property (assign, nonatomic) BOOL dragging;
@property (assign, nonatomic) CGPoint dragOffset;
@property (assign, nonatomic) uint64_t lastRecv;
@property (assign, nonatomic) uint64_t lastSent;
@property (assign, nonatomic) CFTimeInterval lastSampleTime;
@property (assign, nonatomic) double smoothDown;
@property (assign, nonatomic) double smoothUp;
@property (strong, nonatomic) SBSAccessibilityWindowHostingController *hostingController;
/// v1.14：主进程兜底 HUD 用，建窗前绑定到当前 UIWindowScene（否则 _contextId 恒为 0）
@property (assign, nonatomic) BOOL bindToScene;
/// v1.14：主进程兜底 HUD 用，不写守护进程的 pid/ready 标记文件
@property (assign, nonatomic) BOOL isInline;
- (void)registerNotifications;
- (void)registerReloadOnly;
- (void)reloadPrefs;
@end

static SysMonDaemon *gDaemon = nil;
// v1.15：主进程兜底 HUD 的实例。HID 回调要在两个实例之间找窗口，故提前声明。
static SysMonDaemon *gInlineDaemon = nil;

// 与 TrollSpeed HUDApp.mm 的 _HUDEventCallback 同构：
// 把全局 HID 触摸事件合成为 UITouch 注入本进程 UIApplication，由 UIPanGestureRecognizer 驱动拖动。
static void SysMonHIDEventCallback(void *target, void *refcon,
                                   IOHIDServiceRef service, IOHIDEventRef event) {
    static Class repCls = Nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        [[NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/AccessibilityUtilities.framework"] load];
        repCls = objc_getClass("AXEventRepresentation");
    });
    AXEventRepresentation *rep = [repCls representationWithHIDEvent:event hidStreamIdentifier:@"UIApplicationEvents"];
    if (!rep) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        UIApplication *app = [UIApplication sharedApplication];
        UIWindow *keyWindow = gDaemon.window ?: [[app windows] firstObject];
        if (!keyWindow) return;
        UIView *keyView = [keyWindow hitTest:[rep location] withEvent:nil];

        UITouchPhase phase = UITouchPhaseEnded;
        if ([rep isTouchDown]) phase = UITouchPhaseBegan;
        else if ([rep isMove]) phase = UITouchPhaseMoved;
        else if ([rep isCancel]) phase = UITouchPhaseCancelled;
        else if ([rep isLift] || [rep isInRange] || [rep isInRangeLift]) phase = UITouchPhaseEnded;

        NSInteger pointerId = [[[[rep handInfo] paths] firstObject] pathIdentity];
        if (pointerId > 0) {
            [TSEventFetcher receiveAXEventID:MIN(MAX(pointerId, 1), 98)
                         atGlobalCoordinate:[rep location]
                             withTouchPhase:phase
                                   inWindow:keyWindow
                                     onView:keyView];
        }
    });
}

@implementation SysMonDaemon

- (void)buildUI {
    CGRect screen = [UIScreen mainScreen].bounds;
    SysMonDaemonWindow *window = nil;
    CGPoint origin = SysMonPrefOrigin(screen);
    self.origin = origin;
    // v1.16：主进程兜底**用与面板等大的小窗口**，而不是全屏 clearColor 窗口。
    // 全屏窗口即使 rootView 做穿透，窗口本身仍是层级 10000010 的触摸接收者，
    // 实测会导致 App 界面整体点不动（用户必须杀进程重进）。等大窗口从结构上就不会吃整屏触摸。
    CGRect windowFrame = self.isInline ? CGRectMake(origin.x, origin.y, kPanelW, kPanelH) : screen;
    if (self.isInline) {
        // v1.14：主进程兜底 HUD 必须绑定现有 UIWindowScene，
        // 否则 _contextId 恒为 0，registerWindow 不生效（v1.6 踩过的坑）。
        UIWindowScene *scene = nil;
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]] &&
                s.activationState != UISceneActivationStateBackground &&
                s.activationState != UISceneActivationStateUnattached) {
                scene = (UIWindowScene *)s;
                break;
            }
        }
        if (scene) {
            window = [[SysMonDaemonWindow alloc] initWithWindowScene:scene];
            window.frame = windowFrame;
        } else {
            window = [[SysMonDaemonWindow alloc] initWithFrame:windowFrame];
        }
        SysMonDaemonLog(@"inline buildUI scene=%@ frame=%@", scene, NSStringFromCGRect(windowFrame));
    } else {
        window = [[SysMonDaemonWindow alloc] initWithFrame:windowFrame];
    }
    window.backgroundColor = [UIColor clearColor];
    window.opaque = NO;
    window.windowLevel = 10000010.0;
    window.userInteractionEnabled = YES;

    // 与 v1.7 真透明版一致：自建 clearColor rootView，避免默认 VC.view 带不透明背景
    CGRect rootFrame = self.isInline ? CGRectMake(0, 0, kPanelW, kPanelH) : screen;
    UIView *root = nil;
    if (self.isInline) {
        SysMonDaemonRootView *rv = [[SysMonDaemonRootView alloc] initWithFrame:rootFrame];
        rv.backgroundColor = [UIColor clearColor];
        rv.userInteractionEnabled = YES;
        // 主进程兜底：整块 rootView 就是面板区域，直接放行
        rv.interactiveRect = rootFrame;
        root = rv;
    } else {
        root = [[UIView alloc] initWithFrame:rootFrame];
        root.backgroundColor = [UIColor clearColor];
        root.userInteractionEnabled = YES;
    }
    window.rootViewController = [[UIViewController alloc] init];
    window.rootViewController.view = root;

    // 主进程兜底：窗口已与面板等大，panel 从 (0,0) 开始；其余模式用屏幕绝对坐标
    CGRect panelFrame = self.isInline ? CGRectMake(0, 0, kPanelW, kPanelH)
                                      : CGRectMake(origin.x, origin.y, kPanelW, kPanelH);
    UIView *panel = [[UIView alloc] initWithFrame:panelFrame];
    panel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.18];
    panel.layer.cornerRadius = 10.0;
    panel.clipsToBounds = YES;
    panel.alpha = SysMonPrefOpacity();
    panel.userInteractionEnabled = YES;
    // v1.14：主进程兜底时用真实触摸手势拖动（HID 合成链只在 root 守护进程里有效）
    SEL panAction = self.isInline ? @selector(panGestureRecognizedInline:)
                                  : @selector(panGestureRecognized:);
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:panAction];
    pan.minimumNumberOfTouches = 1;
    pan.maximumNumberOfTouches = 1;
    [panel addGestureRecognizer:pan];
    [root addSubview:panel];
    if ([root isKindOfClass:[SysMonDaemonRootView class]]) {
        ((SysMonDaemonRootView *)root).interactiveRect = panelFrame;
    }

    UIFont *font = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightSemibold];
    UIColor *netColor = [UIColor colorWithRed:1.0 green:0.72 blue:0.38 alpha:1.0];
    UIColor *cpuColor = [UIColor colorWithRed:0.55 green:0.68 blue:1.0 alpha:1.0];
    UIColor *memColor = [UIColor colorWithRed:0.42 green:0.92 blue:0.62 alpha:1.0];

    self.downLabel = [self makeLabel:CGRectMake(4, 4, 50, 22) font:font color:netColor];
    self.upLabel   = [self makeLabel:CGRectMake(58, 4, 50, 22) font:font color:netColor];
    self.cpuLabel  = [self makeLabel:CGRectMake(4, 30, 50, 22) font:font color:cpuColor];
    self.memLabel  = [self makeLabel:CGRectMake(58, 30, 50, 22) font:font color:memColor];
    [panel addSubview:self.downLabel];
    [panel addSubview:self.upLabel];
    [panel addSubview:self.cpuLabel];
    [panel addSubview:self.memLabel];

    window.hidden = NO;
    if (self.isInline) {
        // v1.16：主进程兜底**绝不能** makeKeyAndVisible。
        // 它会把 App 自己的 key window 抢走，导致主界面无法操作（必须杀进程重进才能设置）。
        // 只把窗口显示出来即可；拖动用真实手指手势，不需要它是 key window。
        SysMonDaemonLog(@"inline window shown level=%.0f", window.windowLevel);
    } else {
        [window makeKeyAndVisible];
    }

    // v1.15（关键修正）：主进程兜底 HUD **也必须**交给 SpringBoard 托管。
    // v1.14 为了“更干净”跳过了托管，结果窗口只是普通 App 窗口，App 一进后台就被
    // SpringBoard 移出屏幕 —— 表现就是「应用内透明能看到网速，一离开应用悬浮窗就没了」。
    // v1.7 之所以能在别的 App 之上真透明显示，靠的正是这里的 registerWindowWithContextID。
    // TrollStore 签名让 com.apple.springboard.accessibility-window-hosting 权限真实生效，
    // 主进程同样能托管（v1.7 已真机验证）。
    unsigned int contextId = [window _contextId];
    if (contextId == 0) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.2, false);
        contextId = [window _contextId];
    }
    SysMonDaemonLog(@"buildUI window=%@ contextId=%u inline=%d", window, contextId, (int)self.isInline);
    if (contextId != 0) {
        [[NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices"] load];
        // 与 TrollSpeed HUDMainApplicationDelegate 一致，用 NSInvocation 调用，
        // 避免 ARM64 下 unsigned int + double 的直接消息发送参数约定差异。
        self.hostingController = [[objc_getClass("SBSAccessibilityWindowHostingController") alloc] init];
        double windowLevel = window.windowLevel;
        NSMethodSignature *sig = [NSMethodSignature signatureWithObjCTypes:"v@:Id"];
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        [inv setTarget:self.hostingController];
        [inv setSelector:NSSelectorFromString(@"registerWindowWithContextID:atLevel:")];
        [inv setArgument:&contextId atIndex:2];
        [inv setArgument:&windowLevel atIndex:3];
        [inv invoke];
        // 注册后再次确认窗口层无 opaque 背景，防止托管过程重置
        window.backgroundColor = [UIColor clearColor];
        window.opaque = NO;
        self.window = window;
        self.panel = panel;
        if (!self.isInline) {
            [@"ready" writeToFile:kReadyPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
        SysMonDaemonLog(@"registered ready inline=%d", (int)self.isInline);
    } else {
        // 窗口仍留在 App 进程内（仅前台可见），不至于彻底白干
        self.window = window;
        self.panel = panel;
        if (!self.isInline) {
            [@"no-context" writeToFile:kReadyPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
        SysMonDaemonLog(@"no-context inline=%d", (int)self.isInline);
    }
}

- (void)registerNotifications {
    int dismissToken = 0;
    notify_register_dispatch(kDismissNotify.UTF8String, &dismissToken, dispatch_get_main_queue(), ^(int token) {
        notify_cancel(token);
        [[NSFileManager defaultManager] removeItemAtPath:kPidPath error:nil];
        [[NSFileManager defaultManager] removeItemAtPath:kReadyPath error:nil];
        exit(0);
    });
    int reloadToken = 0;
    notify_register_dispatch(kReloadNotify.UTF8String, &reloadToken, dispatch_get_main_queue(), ^(int token) {
        [gDaemon reloadPrefs];
        [gInlineDaemon reloadPrefs];
    });
}

/// v1.15：主进程兜底**绝不能**注册 dismiss（那条通知会 exit(0)，会把主 App 杀掉），
/// 只注册透明度/位置刷新。
- (void)registerReloadOnly {
    int reloadToken = 0;
    notify_register_dispatch(kReloadNotify.UTF8String, &reloadToken, dispatch_get_main_queue(), ^(int token) {
        [gDaemon reloadPrefs];
        [gInlineDaemon reloadPrefs];
    });
}

- (UILabel *)makeLabel:(CGRect)frame font:(UIFont *)font color:(UIColor *)color {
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

- (void)tick {
    if (!self.panel) return;
    uint64_t recv = 0, sent = 0;
    SysMonReadNet(&recv, &sent);
    CFTimeInterval now = CACurrentMediaTime();
    double elapsed = self.lastSampleTime > 0 ? now - self.lastSampleTime : 0;
    if (elapsed > 0.05) {
        double dDown = (double)(recv >= self.lastRecv ? recv - self.lastRecv : 0);
        double dUp   = (double)(sent >= self.lastSent ? sent - self.lastSent : 0);
        double rawDown = dDown < 1e12 ? dDown / elapsed : 0;
        double rawUp   = dUp < 1e12 ? dUp / elapsed : 0;
        self.smoothDown = self.smoothDown * 0.55 + rawDown * 0.45;
        self.smoothUp   = self.smoothUp * 0.55 + rawUp * 0.45;
    }
    self.lastRecv = recv;
    self.lastSent = sent;
    self.lastSampleTime = now;

    double cpu = SysMonReadCPU();
    double mem = SysMonReadMem();
    self.downLabel.text = SysMonFormatSpeed(self.smoothDown < 1024 ? 0 : self.smoothDown);
    self.upLabel.text   = SysMonFormatSpeed(self.smoothUp < 1024 ? 0 : self.smoothUp);
    self.cpuLabel.text  = cpu >= 0 ? [NSString stringWithFormat:@"CPU %.0f%%", cpu * 100.0] : @"CPU —";
    self.memLabel.text  = [NSString stringWithFormat:@"内存 %.0f%%", mem * 100.0];
}

- (void)panGestureRecognized:(UIPanGestureRecognizer *)g {
    if (!self.panel || !self.window) return;
    CGPoint loc = [g locationInView:self.window];
    if (g.state == UIGestureRecognizerStateBegan) {
        self.dragOffset = CGPointMake(loc.x - self.panel.frame.origin.x,
                                      loc.y - self.panel.frame.origin.y);
        return;
    }
    if (g.state == UIGestureRecognizerStateChanged || g.state == UIGestureRecognizerStateEnded) {
        CGRect screen = [UIScreen mainScreen].bounds;
        CGFloat x = MIN(MAX(loc.x - self.dragOffset.x, 4.0), CGRectGetWidth(screen) - kPanelW - 4.0);
        CGFloat y = MIN(MAX(loc.y - self.dragOffset.y, 52.0), CGRectGetHeight(screen) - kPanelH - 8.0);
        self.origin = CGPointMake(x, y);
        self.panel.frame = CGRectMake(x, y, kPanelW, kPanelH);
        NSMutableDictionary *prefs = SysMonLoadPrefs();
        prefs[kKeyOriginX] = @(x);
        prefs[kKeyOriginY] = @(y);
        SysMonSavePrefs(prefs);
    }
}

- (void)reloadPrefs {
    if (!self.panel) return;
    self.panel.alpha = SysMonPrefOpacity();
    CGPoint origin = SysMonPrefOrigin([UIScreen mainScreen].bounds);
    self.origin = origin;
    if (self.isInline) {
        // 主进程兜底：窗口本身就是那个小窗，移动窗口即可
        self.window.frame = CGRectMake(origin.x, origin.y, kPanelW, kPanelH);
        return;
    }
    CGRect newFrame = CGRectMake(origin.x, origin.y, kPanelW, kPanelH);
    self.panel.frame = newFrame;
    UIView *rootView = self.panel.superview;
    if ([rootView isKindOfClass:[SysMonDaemonRootView class]]) {
        ((SysMonDaemonRootView *)rootView).interactiveRect = newFrame;
    }
}

/// v1.16：主进程兜底手拖动。
/// 窗口与面板等大，所以拖动时**必须直接移动窗口**（面板在窗口内始终是 (0,0)），
/// 否则动的是窗口内部的面板，窗口本身不动，看起来就像拖不动。
- (void)panGestureRecognizedInline:(UIPanGestureRecognizer *)g {
    if (!self.window) return;
    CGRect screen = [UIScreen mainScreen].bounds;
    // 用屏幕坐标系里的位移，避免窗口自身移动导致坐标跟着漂移
    CGPoint translation = [g translationInView:nil];
    if (g.state == UIGestureRecognizerStateBegan) {
        self.origin = self.window.frame.origin;
        return;
    }
    if (g.state == UIGestureRecognizerStateChanged || g.state == UIGestureRecognizerStateEnded) {
        CGFloat x = MIN(MAX(self.origin.x + translation.x, 4.0), CGRectGetWidth(screen) - kPanelW - 4.0);
        CGFloat y = MIN(MAX(self.origin.y + translation.y, 52.0), CGRectGetHeight(screen) - kPanelH - 8.0);
        self.window.frame = CGRectMake(x, y, kPanelW, kPanelH);
        [g setTranslation:CGPointZero inView:nil];
        self.origin = CGPointMake(x, y);
        if (g.state == UIGestureRecognizerStateEnded) {
            NSMutableDictionary *prefs = SysMonLoadPrefs();
            prefs[kKeyOriginX] = @(x);
            prefs[kKeyOriginY] = @(y);
            SysMonSavePrefs(prefs);
            notify_post(kReloadNotify.UTF8String);
        }
    }
}

@end

@implementation SysMonDaemonDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    SysMonDaemonLog(@"didFinishLaunching enter");
    SysMonDaemon *daemon = gDaemon;
    if (!daemon) { SysMonDaemonLog(@"didFinishLaunching gDaemon=nil"); return YES; }
    [daemon buildUI];
    [TSEventFetcher prepare];
    [daemon tick];
    [NSTimer scheduledTimerWithTimeInterval:0.5 target:daemon selector:@selector(tick) userInfo:nil repeats:YES];
    [daemon registerNotifications];
    SysMonDaemonLog(@"didFinishLaunching done");
    return YES;
}
@end

#pragma mark - 进程入口

// v1.14（iOS 16 关键修复）：
// iOS 16 起私有框架全部并入 dyld 共享缓存，且框架名大小写敏感：
// 正确名字是 BackBoardServices（大写 B），旧代码写的 BackboardServices（小写 b）在 iOS 16 上
// dlopen 直接返回 NULL（errno=2）。
// 后果是 GSInitialize / BKSDisplayServicesStart / UIApplicationInitialize /
// UIApplicationInstantiateSingleton / BKSHIDEventRegisterEventCallback 全部为 NULL，
// UIApplication 单例永远建不出来（日志里 app=(null)），delegate 的建窗函数不会被调用，
// 窗口不存在 → 进程退出 → 主 App 回退画中画 → 黑块 + 网速不刷新。
//
// 现在：先按正确大小写 dlopen（配合 RTLD_GLOBAL 让符号进全局作用域），
// 再走 dlsym(RTLD_DEFAULT) 全镜像搜索——UIKit 本身就链接了 BackBoardServices，
// 因此即使 dlopen 被共享缓存拒绝，符号也能从已加载镜像里取到。
static void *SysMonBKSResolve(NSString *symbol) {
    static dispatch_once_t onceToken;
    static void *handles[8] = {NULL};
    static int handleCount = 0;
    dispatch_once(&onceToken, ^{
        // 这几个符号分散在不同框架里，缺一个就会整链失败：
        //   GSInitialize / GSEventInitialize / GSEventPushRunLoopMode -> GraphicsServices
        //   UIApplicationInitialize / UIApplicationInstantiateSingleton -> UIKit
        //   BKSDisplayServicesStart / BKSHIDEventRegisterEventCallback -> BackBoardServices
        NSArray<NSString *> *paths = @[
            @"/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices",
            @"/System/Library/PrivateFrameworks/GraphicsServices.framework/GraphicsServices",
            @"/usr/lib/libGraphicsServices.dylib",
            @"BackBoardServices",
            @"GraphicsServices",
            @"UIKit",
            @"/System/Library/Frameworks/UIKit.framework/UIKit",
            @"/System/Library/PrivateFrameworks/BackboardServices.framework/BackboardServices",
        ];
        for (NSString *p in paths) {
            if (handleCount >= 8) break;
            void *h = dlopen([p UTF8String], RTLD_LAZY | RTLD_GLOBAL);
            SysMonDaemonLog(@"dlopen %@ -> %p", p, h);
            if (h) handles[handleCount++] = h;
        }
    });
    // 1) 全局作用域（最可靠：UIKit / 私有框架已映射进本进程时直接可取）
    void *sym = dlsym(RTLD_DEFAULT, [symbol UTF8String]);
    if (sym) return sym;
    // 2) 逐个 handle 精确查找
    for (int i = 0; i < handleCount; i++) {
        sym = dlsym(handles[i], [symbol UTF8String]);
        if (sym) return sym;
    }
    return NULL;
}

int SysMonCheckHUDDaemon(void) {
    NSString *s = [NSString stringWithContentsOfFile:kPidPath encoding:NSUTF8StringEncoding error:nil];
    pid_t pid = s ? (pid_t)s.intValue : 0;
    if (pid <= 0) return 0;
    if (kill(pid, 0) == 0) return 1;
    // v1.14：守护进程以 root 身份运行，主 App 是 mobile，kill 会返回 EPERM。
    // EPERM 说明进程存在但无权发信号，必须算「活着」，否则会误判成「已退出」。
    if (errno == EPERM) return 1;
    return 0;
}

void SysMonRunHUDDaemon(void) {
    @autoreleasepool {
        [[NSFileManager defaultManager] createDirectoryAtPath:[kPidPath stringByDeletingLastPathComponent]
                                  withIntermediateDirectories:YES attributes:nil error:nil];
        [@"" writeToFile:kLogPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        SysMonDaemonLog(@"entry pid=%d", getpid());

        // v1.14：清掉上一个残留的守护进程。
        // 主 App 以 mobile 身份运行，无法对 root 守护进程发信号（EPERM），
        // 所以必须由本进程（root）自己回收旧实例，否则会不断堆积僵尸进程。
        NSString *oldPidStr = [NSString stringWithContentsOfFile:kPidPath encoding:NSUTF8StringEncoding error:nil];
        pid_t oldPid = oldPidStr ? (pid_t)oldPidStr.intValue : 0;
        if (oldPid > 0 && oldPid != getpid() && kill(oldPid, 0) == 0) {
            SysMonDaemonLog(@"killing stale daemon pid=%d", oldPid);
            kill(oldPid, SIGKILL);
            usleep(200000);
        }
        NSSetUncaughtExceptionHandler(&SysMonDaemonException);
        signal(SIGABRT, SysMonDaemonSignal);
        signal(SIGSEGV, SysMonDaemonSignal);
        signal(SIGBUS, SysMonDaemonSignal);
        signal(SIGILL, SysMonDaemonSignal);
        signal(SIGTERM, SysMonDaemonSignal);
        signal(SIGHUP, SysMonDaemonSignal);
        [[NSString stringWithFormat:@"%d", getpid()] writeToFile:kPidPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        [[NSFileManager defaultManager] removeItemAtPath:kReadyPath error:nil];

        // v1.13：逐行对齐 TrollSpeed HUDApp.mm 的 -hud 初始化链，逐步落盘便于定位
        [UIScreen initialize];
        CFRunLoopGetCurrent();
        SysMonDaemonLog(@"screen+runloop ok");

        // v1.14：符号解析统一走 SysMonBKSResolve（已在内部 dlopen 正确大小写的
        // BackBoardServices 并以 RTLD_GLOBAL 加载，再从 RTLD_DEFAULT 取符号）。
        void (*GSInitializeFn)(void) = (void (*)(void))SysMonBKSResolve(@"GSInitialize");
        void (*BKSDisplayServicesStartFn)(void) = (void (*)(void))SysMonBKSResolve(@"BKSDisplayServicesStart");
        void (*UIApplicationInitializeFn)(void) = (void (*)(void))SysMonBKSResolve(@"UIApplicationInitialize");
        void (*UIApplicationInstantiateSingletonFn)(id) = (void (*)(id))SysMonBKSResolve(@"UIApplicationInstantiateSingleton");
        void (*GSEventInitializeFn)(Boolean) = (void (*)(Boolean))SysMonBKSResolve(@"GSEventInitialize");
        void (*GSEventPushRunLoopModeFn)(CFStringRef) = (void (*)(CFStringRef))SysMonBKSResolve(@"GSEventPushRunLoopMode");
        void * (*registerHIDFn)(void (*)(void *, void *, IOHIDServiceRef, IOHIDEventRef)) =
            (void * (*)(void (*)(void *, void *, IOHIDServiceRef, IOHIDEventRef)))
            SysMonBKSResolve(@"BKSHIDEventRegisterEventCallback");
        SysMonDaemonLog(@"dlsym GS=%p BKS=%p UIInit=%p UISingle=%p HID=%p",
                        GSInitializeFn, BKSDisplayServicesStartFn, UIApplicationInitializeFn,
                        UIApplicationInstantiateSingletonFn, registerHIDFn);

        if (!UIApplicationInstantiateSingletonFn) {
            // 拿不到单例工厂，插件进程无法成立，明确落盘而不是静默退出
            SysMonDaemonLog(@"FATAL: UIApplicationInstantiateSingleton unresolved (iOS %@)", [UIDevice currentDevice].systemVersion);
            [@"no-context" writeToFile:kReadyPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
            return;
        }

        if (GSInitializeFn) GSInitializeFn();
        if (BKSDisplayServicesStartFn) BKSDisplayServicesStartFn();
        if (UIApplicationInitializeFn) UIApplicationInitializeFn();
        SysMonDaemonLog(@"BKS init done");

        if (UIApplicationInstantiateSingletonFn) UIApplicationInstantiateSingletonFn(objc_getClass("SysMonDaemonApplication"));
        [UIApplication.sharedApplication setDelegate:[[SysMonDaemonDelegate alloc] init]];
        [UIApplication.sharedApplication _accessibilityInit];
        SysMonDaemonLog(@"singleton+delegate ok app=%@", UIApplication.sharedApplication);

        [NSRunLoop currentRunLoop];
        if (registerHIDFn) {
            registerHIDFn(SysMonHIDEventCallback);
        }
        if (@available(iOS 15.0, *)) {
            if (GSEventInitializeFn) GSEventInitializeFn(0);
            if (GSEventPushRunLoopModeFn) GSEventPushRunLoopModeFn(kCFRunLoopDefaultMode);
        }
        SysMonDaemonLog(@"HID+GSEvent ok");

        // delegate 的 didFinishLaunchingWithOptions: 会在 __completeAndRunAsPlugin 中建窗，
        // 因此 gDaemon 必须在此之前就绪。
        gDaemon = [[SysMonDaemon alloc] init];
        [UIApplication.sharedApplication __completeAndRunAsPlugin];
        SysMonDaemonLog(@"completeAndRunAsPlugin done ready=%@",
                        [NSString stringWithContentsOfFile:kReadyPath encoding:NSUTF8StringEncoding error:nil] ?: @"none");

        // v1.13：保底 runloop source，避免事件链未装好时 CFRunLoopRun 立即空转返回导致进程退出
        CFRunLoopSourceContext ctx = {0};
        CFRunLoopSourceRef keep = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &ctx);
        if (keep) CFRunLoopAddSource(CFRunLoopGetMain(), keep, kCFRunLoopDefaultMode);
        SysMonDaemonLog(@"runloop enter");
        CFRunLoopRun();
        SysMonDaemonLog(@"runloop returned");
    }
}

#pragma mark - v1.14 主进程兜底 HUD（root 守护进程起不来时用）

BOOL SysMonRunInlineHUD(void) {
    @autoreleasepool {
        if (gInlineDaemon && gInlineDaemon.panel && gInlineDaemon.window) {
            return YES;
        }
        SysMonDaemon *daemon = [[SysMonDaemon alloc] init];
        daemon.isInline = YES;
        gInlineDaemon = daemon;
        [daemon buildUI];
        if (!daemon.window || !daemon.panel) {
            SysMonDaemonLog(@"inline HUD failed: no window/panel");
            gInlineDaemon = nil;
            return NO;
        }
        [daemon tick];
        [NSTimer scheduledTimerWithTimeInterval:0.5 target:daemon selector:@selector(tick) userInfo:nil repeats:YES];
        [daemon registerReloadOnly];
        SysMonDaemonLog(@"inline HUD up");
        return YES;
    }
}

void SysMonStopInlineHUD(void) {
    SysMonDaemon *daemon = gInlineDaemon;
    if (!daemon) return;
    gInlineDaemon = nil;
    [daemon.window setHidden:YES];
    daemon.window = nil;
    daemon.panel = nil;
    SysMonDaemonLog(@"inline HUD stopped");
}
