#import <Foundation/Foundation.h>

/// 主 App 侧：以 root 权限拉起 / 停止独立 HUD 守护进程（TrollSpeed 同款架构）。
/// 守护进程自己采样、自己渲染、自己处理拖动，不随主 App 进入后台而挂起。
@interface SysMonHUD : NSObject

+ (BOOL)supported;
+ (BOOL)startDaemon;
+ (void)stopDaemon;
+ (BOOL)isDaemonRunning;
+ (void)setHudOpacity:(double)opacity;
+ (NSString *)lastError;

/// v1.14：root 守护进程不可用时的兜底——在主 App 进程内建真透明 HUD（可透视，后台会冻结）。
+ (BOOL)startInlineHUD;
+ (void)stopInlineHUD;

/// v1.15：守护进程完整启动日志（定位 -hud 死在哪一步）
+ (NSString *)fullLog;

@end
