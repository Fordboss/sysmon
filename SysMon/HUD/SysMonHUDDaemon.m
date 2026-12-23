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
#import <ifaddrs.h>
#import <sys/socket.h>
#import <net/if.h>
#import <net/if_var.h>
#import <net/if_dl.h>
#import <mach/mach.h>
#import <mach/host_info.h>
#import <mach/vm_page_size.h>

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
// 仅保留拖动所需的 hitTest 放行。
- (BOOL)_ignoresHitTest { return NO; }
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
- (void)registerNotifications;
@end

static SysMonDaemon *gDaemon = nil;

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
    SysMonDaemonWindow *window = [[SysMonDaemonWindow alloc] initWithFrame:screen];
    window.backgroundColor = [UIColor clearColor];
    window.opaque = NO;
    window.windowLevel = 10000010.0;
    // 与 TrollSpeed 一致：窗口本身允许 hitTest 以接收合成 UITouch 拖动；
    // SpringBoard 托管窗口不拦截前台 App 的真实触摸。
    window.userInteractionEnabled = YES;

    // 与 v1.7 真透明版一致：自建全屏 clearColor rootView，避免默认 VC.view 带不透明背景
    UIView *root = [[UIView alloc] initWithFrame:screen];
    root.backgroundColor = [UIColor clearColor];
    root.userInteractionEnabled = YES;
    window.rootViewController = [[UIViewController alloc] init];
    window.rootViewController.view = root;

    CGPoint origin = SysMonPrefOrigin(screen);
    self.origin = origin;
    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(origin.x, origin.y, kPanelW, kPanelH)];
    panel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.18];
    panel.layer.cornerRadius = 10.0;
    panel.clipsToBounds = YES;
    panel.alpha = SysMonPrefOpacity();
    panel.userInteractionEnabled = YES;
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(panGestureRecognized:)];
    pan.minimumNumberOfTouches = 1;
    pan.maximumNumberOfTouches = 1;
    [panel addGestureRecognizer:pan];
    [root addSubview:panel];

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
    [window makeKeyAndVisible];

    unsigned int contextId = [window _contextId];
    if (contextId == 0) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.2, false);
        contextId = [window _contextId];
    }
    SysMonDaemonLog(@"buildUI window=%@ contextId=%u", window, contextId);
    if (contextId != 0) {
        [[NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices"] load];
        // v1.13：与 TrollSpeed HUDMainApplicationDelegate 一致，用 NSInvocation 调用，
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
        [@"ready" writeToFile:kReadyPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        SysMonDaemonLog(@"registered ready");
    } else {
        // 极端兜底：窗口仍留在 App 进程内（仅前台可见），不至于彻底白干
        self.window = window;
        self.panel = panel;
        [@"no-context" writeToFile:kReadyPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        SysMonDaemonLog(@"no-context");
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
    self.panel.frame = CGRectMake(origin.x, origin.y, kPanelW, kPanelH);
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

static void *SysMonDlsym(NSString *framework, NSString *symbol) {
    // dlopen 自带引用计数缓存，重复调用开销极低，不要拿 void* 塞进 NSDictionary
    void *handle = dlopen([framework UTF8String], RTLD_LAZY | RTLD_LOCAL);
    return handle ? dlsym(handle, [symbol UTF8String]) : NULL;
}

int SysMonCheckHUDDaemon(void) {
    NSString *s = [NSString stringWithContentsOfFile:kPidPath encoding:NSUTF8StringEncoding error:nil];
    pid_t pid = s ? (pid_t)s.intValue : 0;
    if (pid > 0 && kill(pid, 0) == 0) return 1;
    return 0;
}

void SysMonRunHUDDaemon(void) {
    @autoreleasepool {
        [[NSFileManager defaultManager] createDirectoryAtPath:[kPidPath stringByDeletingLastPathComponent]
                                  withIntermediateDirectories:YES attributes:nil error:nil];
        [@"" writeToFile:kLogPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        SysMonDaemonLog(@"entry pid=%d", getpid());
        NSSetUncaughtExceptionHandler(&SysMonDaemonException);
        signal(SIGABRT, SysMonDaemonSignal);
        signal(SIGSEGV, SysMonDaemonSignal);
        signal(SIGBUS, SysMonDaemonSignal);
        signal(SIGILL, SysMonDaemonSignal);
        [[NSString stringWithFormat:@"%d", getpid()] writeToFile:kPidPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        [[NSFileManager defaultManager] removeItemAtPath:kReadyPath error:nil];

        // v1.13：逐行对齐 TrollSpeed HUDApp.mm 的 -hud 初始化链，逐步落盘便于定位
        [UIScreen initialize];
        CFRunLoopGetCurrent();
        SysMonDaemonLog(@"screen+runloop ok");

        NSString *bs = @"/System/Library/PrivateFrameworks/BackboardServices.framework/BackboardServices";
        void *bsHandle = dlopen([bs UTF8String], RTLD_LAZY | RTLD_LOCAL);
        SysMonDaemonLog(@"BackboardServices dlopen=%p err=%s", bsHandle, dlerror() ?: "none");
        void (*GSInitializeFn)(void) = (void (*)(void))SysMonDlsym(bs, @"GSInitialize");
        void (*BKSDisplayServicesStartFn)(void) = (void (*)(void))SysMonDlsym(bs, @"BKSDisplayServicesStart");
        void (*UIApplicationInitializeFn)(void) = (void (*)(void))SysMonDlsym(bs, @"UIApplicationInitialize");
        void (*UIApplicationInstantiateSingletonFn)(id) = (void (*)(id))SysMonDlsym(bs, @"UIApplicationInstantiateSingleton");
        void (*GSEventInitializeFn)(Boolean) = (void (*)(Boolean))SysMonDlsym(bs, @"GSEventInitialize");
        void (*GSEventPushRunLoopModeFn)(CFStringRef) = (void (*)(CFStringRef))SysMonDlsym(bs, @"GSEventPushRunLoopMode");
        void * (*registerHIDFn)(void (*)(void *, void *, IOHIDServiceRef, IOHIDEventRef)) =
            (void * (*)(void (*)(void *, void *, IOHIDServiceRef, IOHIDEventRef)))
            SysMonDlsym(bs, @"BKSHIDEventRegisterEventCallback");
        SysMonDaemonLog(@"dlsym GS=%p BKS=%p UIInit=%p UISingle=%p HID=%p",
                        GSInitializeFn, BKSDisplayServicesStartFn, UIApplicationInitializeFn,
                        UIApplicationInstantiateSingletonFn, registerHIDFn);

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
