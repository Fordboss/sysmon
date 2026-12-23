#import "SysMonHUD.h"
#import "SysMonHUDDaemon.h"
#import <dlfcn.h>
#import <objc/runtime.h>
#import <notify.h>
#import <spawn.h>
#import <signal.h>
#import <unistd.h>
#import <mach-o/dyld.h>

extern char **environ;

#define POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE 1
extern int posix_spawnattr_set_persona_np(const posix_spawnattr_t *__restrict, uid_t, uint32_t);
extern int posix_spawnattr_set_persona_uid_np(const posix_spawnattr_t *__restrict, uid_t);
extern int posix_spawnattr_set_persona_gid_np(const posix_spawnattr_t *__restrict, uid_t);

static NSString *const kDismissNotify = @"com.sysmon.hud.dismiss";
static NSString *const kReloadNotify  = @"com.sysmon.hud.reload";
static NSString *const kPidPath       = @"/var/mobile/Library/Caches/com.sysmon.hud.pid";
static NSString *const kReadyPath     = @"/var/mobile/Library/Caches/com.sysmon.hud.ready";
static NSString *const kLogPath       = @"/var/mobile/Library/Caches/com.sysmon.hud.log";
static NSString *const kPrefsPath     = @"/var/mobile/Library/Preferences/com.sysmon.hud.plist";

static NSString *SysMonDaemonLogTail(void) {
    NSString *s = [NSString stringWithContentsOfFile:kLogPath encoding:NSUTF8StringEncoding error:nil];
    if (!s || s.length == 0) return @"";
    NSArray<NSString *> *lines = [s componentsSeparatedByString:@"\n"];
    NSInteger n = (NSInteger)lines.count;
    NSInteger take = MIN(6, n);
    return [[lines subarrayWithRange:NSMakeRange(n - take, take)] componentsJoinedByString:@" | "];
}

/// v1.15：完整日志（主界面「查看完整日志」用），便于一次性定位 daemon 死在哪一步
static NSString *SysMonDaemonFullLog(void) {
    NSString *s = [NSString stringWithContentsOfFile:kLogPath encoding:NSUTF8StringEncoding error:nil];
    return s ?: @"（没有日志，说明 -hud 进程根本没执行到写日志）";
}
static NSString *const kKeyOpacity    = @"opacity";

static NSString *gLastError = @"";

@implementation SysMonHUD

+ (NSString *)fullLog {
    return SysMonDaemonFullLog();
}

+ (BOOL)supported {
    dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices",
           RTLD_LAZY | RTLD_LOCAL);
    return objc_getClass("SBSAccessibilityWindowHostingController") != NULL;
}

+ (NSString *)lastError {
    return gLastError ?: @"";
}

+ (BOOL)isDaemonRunning {
    return SysMonCheckHUDDaemon() == 1;
}

+ (void)setHudOpacity:(double)opacity {
    double clamped = MIN(MAX(opacity, 0.15), 1.0);
    NSMutableDictionary *prefs = [NSMutableDictionary dictionaryWithContentsOfFile:kPrefsPath];
    if (!prefs) prefs = [NSMutableDictionary dictionary];
    prefs[kKeyOpacity] = @(clamped);
    [prefs writeToFile:kPrefsPath atomically:YES];
    notify_post(kReloadNotify.UTF8String);
}

+ (void)stopDaemon {
    // v1.12：旧守护进程收到 dismiss 后是异步 exit，若不等它真正退出，
    // 它会在新进程写完 pid/ready 之后把新文件删掉，造成「已退出」误判。
    NSString *s = [NSString stringWithContentsOfFile:kPidPath encoding:NSUTF8StringEncoding error:nil];
    pid_t pid = s ? (pid_t)s.intValue : 0;
    notify_post(kDismissNotify.UTF8String);
    if (pid > 0) {
        // v1.14：dev 以 root 运行，mobile 发信号会 EPERM，所以只轮询不做强杀
        for (int i = 0; i < 20 && SysMonCheckHUDDaemon() == 1; i++) usleep(50000);
        if (SysMonCheckHUDDaemon() == 1) kill(pid, SIGKILL);  // 通常 EPERM，无害
    }
    [[NSFileManager defaultManager] removeItemAtPath:kPidPath error:nil];
    [[NSFileManager defaultManager] removeItemAtPath:kReadyPath error:nil];
}

+ (BOOL)startInlineHUD {
    @try {
        return SysMonRunInlineHUD() ? YES : NO;
    } @catch (NSException *e) {
        return NO;
    }
}

+ (void)stopInlineHUD {
    SysMonStopInlineHUD();
}

+ (BOOL)startDaemon {
    gLastError = @"";
    [self stopDaemon];

    // v1.11：保留用户已调好的透明度，仅在首次启动时写默认值 0.65；
    // 旧版每次 startDaemon 都强制 setHudOpacity:1.0，会把滑条设置冲掉。
    if (![[NSFileManager defaultManager] fileExistsAtPath:kPrefsPath]) {
        [self setHudOpacity:0.65];
    }

    uint32_t size = 0;
    _NSGetExecutablePath(NULL, &size);
    char *path = (char *)calloc(1, size);
    if (_NSGetExecutablePath(path, &size) != 0) {
        free(path);
        gLastError = @"无法定位 App 可执行文件";
        return NO;
    }

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_set_persona_np(&attr, 99, POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE);
    posix_spawnattr_set_persona_uid_np(&attr, 0);
    posix_spawnattr_set_persona_gid_np(&attr, 0);
    posix_spawnattr_setpgroup(&attr, 0);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);

    pid_t pid = 0;
    const char *args[] = { path, "-hud", NULL };
    int rc = posix_spawn(&pid, path, NULL, &attr, (char **)args, environ);
    posix_spawnattr_destroy(&attr);
    free(path);

    if (rc != 0) {
        gLastError = [NSString stringWithFormat:@"root 拉起失败：%s", strerror(rc)];
        return NO;
    }
    // 刻意不 waitpid：TrollSpeed 关键设计，让 HUD 守护进程脱离主 App 独立常驻。
    // 等待窗口注册完成标记，区分「进程崩了」和「进程活着但窗口没建起来」。
    NSString *reason = nil;
    BOOL ready = NO;
    for (int i = 0; i < 40; i++) {
        usleep(50000);
        NSString *state = [NSString stringWithContentsOfFile:kReadyPath encoding:NSUTF8StringEncoding error:nil];
        if ([state isEqualToString:@"ready"]) { ready = YES; break; }
        if ([state isEqualToString:@"no-context"]) {
            reason = @"窗口 _contextId=0，SpringBoard 注册失败";
            break;
        }
        if (![self isDaemonRunning]) {
            reason = [NSString stringWithFormat:@"HUD 守护进程 pid=%d 已退出", pid];
            break;
        }
    }
    if (!ready) {
        NSString *base = reason ?: [NSString stringWithFormat:@"HUD 守护进程 pid=%d 2 秒内未完成窗口注册", pid];
        NSString *logTail = SysMonDaemonLogTail();
        gLastError = logTail.length ? [NSString stringWithFormat:@"%@ · 日志: %@", base, logTail] : base;
        return NO;
    }
    return YES;
}

@end
